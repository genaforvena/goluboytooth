//! `gbt rec NAME...`: record named endpoints on the hub to `NAME.wav` (raw s16le mono
//! 16 kHz WAV) until Ctrl-C.
//!
//! Names resolve through the `endpoints` object of the site file
//! (`${GBT_DEVICES:-$HOME/.config/goluboytooth/devices.json}`):
//!
//!     {"endpoints": {
//!        "bose": {"source": "capture"},
//!        "mac":  {"source": "pipe", "path": "/path/to/mac.fifo"}
//!     }}
//!
//! `capture` creates a subscriber FIFO `<capture-dir>/<name>.fifo` for the shared capture
//! fanout (row 8.1); `pipe` reads an existing FIFO or stream path (the Mac sends its mic over
//! SSH into it, row 8.3). An unknown name, an absent path/FIFO or a silent source (no bytes or
//! only zero samples) is named on stderr and makes the exit status 1 while the other named
//! endpoints keep recording. The WAV header is rewritten after every block, so a `kill -9`
//! leaves a playable file.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;

const sample_rate = 16000;
const channels = 1;
const bits = 16;
const block_bytes = 4096;

var stop = std.atomic.Value(bool).init(false);

fn onSignal(_: linux.SIG) callconv(.c) void {
    stop.store(true, .release);
}

const Kind = enum { capture, pipe };

const Rec = struct {
    name: []const u8,
    kind: Kind = .pipe,
    fd: i32 = -1,
    wav_fd: i32 = -1,
    fifo_path: ?[:0]const u8 = null,
    data_bytes: u64 = 0,
    any_nonzero: bool = false,
    failed: bool = false,
};

fn sleepMs(ms: i64) void {
    var req: linux.timespec = .{
        .sec = @intCast(@divTrunc(ms, 1000)),
        .nsec = @intCast(@mod(ms, 1000) * std.time.ns_per_ms),
    };
    _ = linux.nanosleep(&req, null);
}

fn wavHeader(buf: *[44]u8, data_len: u64) void {
    const riff_size: u32 = @intCast(@min(36 + data_len, std.math.maxInt(u32)));
    const data_size: u32 = @intCast(@min(data_len, std.math.maxInt(u32)));
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], riff_size, .little);
    @memcpy(buf[8..12], "WAVE");
    @memcpy(buf[12..16], "fmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, buf[22..24], channels, .little);
    std.mem.writeInt(u32, buf[24..28], sample_rate, .little);
    std.mem.writeInt(u32, buf[28..32], sample_rate * channels * (bits / 8), .little);
    std.mem.writeInt(u16, buf[32..34], channels * (bits / 8), .little);
    std.mem.writeInt(u16, buf[34..36], bits, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], data_size, .little);
}

fn writeAllAt(fd: i32, data: []const u8, offset: u64) bool {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.pwrite(fd, data[off..].ptr, data.len - off, @intCast(offset + off));
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return false;
                off += rc;
            },
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

fn updateHeader(rec: *Rec) bool {
    var hdr: [44]u8 = undefined;
    wavHeader(&hdr, rec.data_bytes);
    return writeAllAt(rec.wav_fd, &hdr, 0);
}

fn openWav(io: Io, allocator: std.mem.Allocator, rec: *Rec) bool {
    const out_name = std.fmt.allocPrint(allocator, "{s}.wav", .{rec.name}) catch return false;
    const out_z = allocator.dupeSentinel(u8, out_name, 0) catch return false;
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const rc = linux.openat(linux.AT.FDCWD, out_z.ptr, flags, 0o644);
    _ = io;
    if (linux.errno(rc) != .SUCCESS) return false;
    rec.wav_fd = @intCast(rc);
    return updateHeader(rec);
}

fn endpointFromValue(arena: std.mem.Allocator, capturedir: []const u8, name: []const u8, val: std.json.Value) ?struct { kind: Kind, path: ?[]const u8 } {
    if (val != .object) return null;
    const obj = val.object;
    const src_val = obj.get("source") orelse return null;
    if (src_val != .string) return null;
    const src = src_val.string;
    if (std.mem.eql(u8, src, "capture")) {
        const path = std.fmt.allocPrint(arena, "{s}/{s}.fifo", .{ capturedir, name }) catch return null;
        return .{ .kind = .capture, .path = path };
    }
    if (std.mem.eql(u8, src, "pipe")) {
        const path_val = obj.get("path") orelse return null;
        if (path_val != .string or path_val.string.len == 0) return null;
        return .{ .kind = .pipe, .path = path_val.string };
    }
    return null;
}

fn openSource(io: Io, allocator: std.mem.Allocator, rec: *Rec, path: []const u8) enum { opened, absent } {
    const z = allocator.dupeSentinel(u8, path, 0) catch return .absent;
    if (rec.kind == .capture) {
        const dir_path = std.fs.path.dirname(path) orelse ".";
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch return .absent;
        _ = linux.unlinkat(linux.AT.FDCWD, z.ptr, 0);
        const mode: linux.mode_t = linux.S.IFIFO | 0o600;
        const mrc = linux.mknodat(linux.AT.FDCWD, z.ptr, mode, 0);
        if (linux.errno(mrc) != .SUCCESS) return .absent;
        const flags: linux.O = .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true };
        const rc = linux.openat(linux.AT.FDCWD, z.ptr, flags, 0);
        if (linux.errno(rc) != .SUCCESS) {
            _ = linux.unlinkat(linux.AT.FDCWD, z.ptr, 0);
            return .absent;
        }
        rec.fd = @intCast(rc);
        rec.fifo_path = z;
        return .opened;
    }
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true };
    const rc = linux.openat(linux.AT.FDCWD, z.ptr, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return .absent;
    rec.fd = @intCast(rc);
    return .opened;
}

fn failLine(w: *std.Io.Writer, name: []const u8, why: []const u8) void {
    w.print("gbt rec: {s}: {s}\n", .{ name, why }) catch {};
    w.flush() catch {};
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var err_buf: [512]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .init(.stderr(), init.io, &err_buf);
    const err = &stderr_writer.interface;

    if (args.len < 3 or !std.mem.eql(u8, args[1], "rec")) {
        try err.writeAll("usage: gbt rec NAME...\n");
        try err.flush();
        return 3;
    }
    for (args[2..]) |arg| {
        if (std.mem.startsWith(u8, arg, "-")) {
            try err.writeAll("usage: gbt rec NAME...\n");
            try err.flush();
            return 3;
        }
    }

    const site_path = if (init.environ_map.get("GBT_DEVICES")) |p| p else blk: {
        const home = init.environ_map.get("HOME") orelse "";
        break :blk try std.fmt.allocPrint(arena, "{s}/.config/goluboytooth/devices.json", .{home});
    };
    const capturedir = if (init.environ_map.get("GBT_CAPTURE_DIR")) |p| p else blk: {
        if (init.environ_map.get("XDG_CONFIG_HOME")) |cfg| {
            break :blk try std.fmt.allocPrint(arena, "{s}/goluboytooth/capture.d", .{cfg});
        }
        const home = init.environ_map.get("HOME") orelse "";
        break :blk try std.fmt.allocPrint(arena, "{s}/.config/goluboytooth/capture.d", .{home});
    };

    const text = std.Io.Dir.cwd().readFileAlloc(init.io, site_path, arena, .limited(1 << 20)) catch {
        try err.print("gbt rec: cannot read site file {s}\n", .{site_path});
        try err.flush();
        return 1;
    };
    const root = std.json.parseFromSlice(std.json.Value, arena, text, .{}) catch {
        try err.print("gbt rec: cannot parse site file {s}\n", .{site_path});
        try err.flush();
        return 1;
    };
    if (root.value != .object) {
        try err.print("gbt rec: cannot parse site file {s}\n", .{site_path});
        try err.flush();
        return 1;
    }
    const endpoints_val = root.value.object.get("endpoints");

    stop.store(false, .release);
    var sigact: linux.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.mem.zeroes(linux.sigset_t),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.INT, &sigact, null);
    _ = linux.sigaction(linux.SIG.TERM, &sigact, null);
    // A vanished reader must never kill the recorder.
    var pipe_ign: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = std.mem.zeroes(linux.sigset_t),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.PIPE, &pipe_ign, null);

    const names = args[2..];
    const recs = try arena.alloc(Rec, names.len);
    var count: usize = 0;
    var any_failed = false;
    for (names, 0..) |name, idx| {
        // A duplicated name records once: a second open would unlink/recreate a capture
        // subscriber FIFO or add a second reader on a pipe FIFO, clobbering the WAV.
        var dup = false;
        for (names[0..idx]) |prev| {
            if (std.mem.eql(u8, prev, name)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        var rec: Rec = .{ .name = name };
        const cfg_val: ?std.json.Value = if (endpoints_val) |ev|
            (if (ev == .object) ev.object.get(name) else null)
        else
            null;
        if (cfg_val == null) {
            failLine(err, name, "unknown endpoint");
            any_failed = true;
            continue;
        }
        const cfg = endpointFromValue(arena, capturedir, name, cfg_val.?) orelse {
            failLine(err, name, "unknown endpoint");
            any_failed = true;
            continue;
        };
        rec.kind = cfg.kind;
        if (openSource(init.io, arena, &rec, cfg.path.?) == .absent) {
            failLine(err, name, "absent");
            any_failed = true;
            continue;
        }
        if (!openWav(init.io, arena, &rec)) {
            failLine(err, name, "absent");
            _ = linux.close(rec.fd);
            if (rec.fifo_path) |p| _ = linux.unlinkat(linux.AT.FDCWD, p.ptr, 0);
            any_failed = true;
            continue;
        }
        recs[count] = rec;
        count += 1;
    }

    const active = recs[0..count];
    const fds = try arena.alloc(linux.pollfd, @max(active.len, 1));
    var buf: [block_bytes]u8 = undefined;
    while (!stop.load(.acquire)) {
        if (active.len == 0) {
            sleepMs(20);
            continue;
        }
        const n = active.len;
        for (0..n) |i| fds[i] = .{ .fd = active[i].fd, .events = linux.POLL.IN, .revents = 0 };
        const prc = linux.poll(fds.ptr, @intCast(n), 50);
        const perr = linux.errno(prc);
        if (perr != .SUCCESS and perr != .INTR) {
            sleepMs(20);
            continue;
        }
        if (perr == .INTR) continue;
        var any_ready = false;
        var progress = false;
        for (0..n) |i| {
            if ((fds[i].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) == 0) continue;
            any_ready = true;
            const rec = &active[i];
            if (rec.fd < 0) continue;
            const rc = linux.read(rec.fd, buf[0..].ptr, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) continue; // no writer yet / writer closed: wait, not an end
                    progress = true;
                    const chunk = buf[0..rc];
                    // Whole s16 samples only: keep the WAV even.
                    const nbytes = chunk.len - (chunk.len % 2);
                    if (nbytes == 0) continue;
                    const out = chunk[0..nbytes];
                    if (!writeAllAt(rec.wav_fd, out, 44 + rec.data_bytes)) {
                        failLine(err, rec.name, "write failed");
                        rec.failed = true;
                        any_failed = true;
                        _ = linux.close(rec.fd);
                        rec.fd = -1;
                        continue;
                    }
                    rec.data_bytes += nbytes;
                    for (out) |b| {
                        if (b != 0) {
                            rec.any_nonzero = true;
                            break;
                        }
                    }
                    if (!updateHeader(rec)) {
                        failLine(err, rec.name, "write failed");
                        rec.failed = true;
                        any_failed = true;
                    }
                },
                .INTR, .AGAIN => continue,
                else => continue,
            }
        }
        // A FIFO with no writer polls POLLHUP immediately forever; don't spin on it.
        if (any_ready and !progress) sleepMs(20);
    }

    for (active) |*rec| {
        if (rec.fd >= 0) _ = linux.close(rec.fd);
        if (rec.fifo_path) |p| _ = linux.unlinkat(linux.AT.FDCWD, p.ptr, 0);
        if (rec.wav_fd >= 0) {
            if (!updateHeader(rec)) {
                failLine(err, rec.name, "write failed");
                rec.failed = true;
                any_failed = true;
            }
            _ = linux.close(rec.wav_fd);
        }
        if (!rec.failed and (rec.data_bytes == 0 or !rec.any_nonzero)) {
            failLine(err, rec.name, "silent");
            any_failed = true;
        }
    }

    return if (any_failed) 1 else 0;
}
