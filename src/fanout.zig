//! Shared capture fan-out for `netaudio fanout PRIMARY DIR ATTACHED`.
//!
//! One microphone stream (raw s16le mono 16 kHz on stdin) is copied to the primary
//! listener FIFO and to every subscriber FIFO in DIR that currently has a reader.
//! Each outlet is independent: a closed or stalled reader is dropped without
//! disturbing the others. Subscribers create a FIFO in DIR and open it read-write
//! so a probe cannot end their stream; the fanout opens the write side
//! non-blocking and only while a reader exists. ATTACHED is created while the
//! primary blocking-write open is paired with a listener and removed when it is
//! not, so the waiter never probes the primary FIFO with an open-and-close that
//! would hand a blocking listener EOF before the fanout pairs with it.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;

const max_outlets = 32;
const max_name = 255;

const Primary = struct {
    path: [:0]const u8,
    attach_path: [:0]const u8,
    fd: std.atomic.Value(i32) = std.atomic.Value(i32).init(-1),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn setAttached(path: [:0]const u8, on: bool) void {
    if (!on) {
        _ = linux.unlinkat(linux.AT.FDCWD, path.ptr, 0);
        return;
    }
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const rc = linux.openat(linux.AT.FDCWD, path.ptr, flags, 0o644);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    _ = linux.write(fd, "1\n", 2);
    _ = linux.close(fd);
}

const Outlet = struct {
    used: bool = false,
    seen: bool = false,
    fd: i32 = -1,
    name_len: usize = 0,
    name: [max_name + 1]u8 = undefined,
};

fn sleepMs(ms: i64) void {
    var req: linux.timespec = .{
        .sec = @intCast(@divTrunc(ms, 1000)),
        .nsec = @intCast(@mod(ms, 1000) * std.time.ns_per_ms),
    };
    _ = linux.nanosleep(&req, null);
}

fn setNonblock(fd: i32) void {
    const fl = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(fl) != .SUCCESS) return;
    var flags: linux.O = @bitCast(@as(u32, @truncate(fl)));
    flags.NONBLOCK = true;
    _ = linux.fcntl(fd, linux.F.SETFL, @as(usize, @as(u32, @bitCast(flags))));
}

/// The primary listener (Mishe's existing capture.fifo) may open its read side with a
/// blocking open, which only pairs with a blocking write open. Block here in a thread
/// until a reader appears, then hand the non-blocking descriptor to the main loop.
fn primaryWorker(p: *Primary) void {
    while (!p.stop.load(.acquire)) {
        const flags: linux.O = .{ .ACCMODE = .WRONLY, .CLOEXEC = true };
        const rc = linux.openat(linux.AT.FDCWD, p.path.ptr, flags, 0);
        if (linux.errno(rc) != .SUCCESS) {
            sleepMs(20);
            continue;
        }
        const fd: i32 = @intCast(rc);
        setNonblock(fd);
        if (p.stop.load(.acquire)) {
            _ = linux.close(fd);
            break;
        }
        p.fd.store(fd, .release);
        setAttached(p.attach_path, true);
        while (!p.stop.load(.acquire) and p.fd.load(.acquire) == fd) sleepMs(5);
        _ = p.fd.cmpxchgStrong(fd, -1, .acq_rel, .acquire);
        _ = linux.close(fd);
        setAttached(p.attach_path, false);
    }
}

fn writeAllFd(fd: i32, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data[off..].ptr, data.len - off);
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

fn writePrimary(p: *Primary, data: []const u8) void {
    const fd = p.fd.load(.acquire);
    if (fd < 0) return;
    if (!writeAllFd(fd, data)) p.fd.store(-1, .release);
}

fn findOutlet(outlets: []Outlet, name: []const u8) ?*Outlet {
    for (outlets) |*o| {
        if (o.used and o.name_len == name.len and std.mem.eql(u8, o.name[0..o.name_len], name)) return o;
    }
    return null;
}

fn openSubscriber(dir_fd: i32, name: []const u8) i32 {
    var z: [max_name + 1]u8 = undefined;
    if (name.len > max_name) return -1;
    @memcpy(z[0..name.len], name);
    z[name.len] = 0;
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true };
    const rc = linux.openat(dir_fd, @ptrCast(&z), flags, 0);
    if (linux.errno(rc) != .SUCCESS) return -1;
    return @intCast(rc);
}

fn scanOutlets(io: Io, outlets: []Outlet, dir_path: []const u8) void {
    for (outlets) |*o| o.seen = false;
    const opts: Io.Dir.OpenOptions = .{ .iterate = true, .access_sub_paths = false };
    var dir = (if (std.fs.path.isAbsolute(dir_path))
        Io.Dir.openDirAbsolute(io, dir_path, opts)
    else
        Io.Dir.cwd().openDir(io, dir_path, opts)) catch {
        // Directory absent: drop closed outlets, keep live descriptors.
        for (outlets) |*o| {
            if (o.used and o.fd < 0) o.* = .{};
        }
        return;
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .named_pipe) continue;
        if (findOutlet(outlets, entry.name)) |o| {
            if (o.fd < 0) {
                // A dropped outlet may be re-attached under the same FIFO name by a
                // new recorder. openSubscriber fails with ENXIO while no reader is
                // present, so retrying it per scan only succeeds on a fresh reader.
                const fd = openSubscriber(dir.handle, entry.name);
                if (fd < 0) {
                    // The FIFO file outlives its reader; free the slot so stale
                    // names cannot exhaust the table. A fresh reader takes a free
                    // slot on a later scan.
                    o.* = .{};
                    continue;
                }
                o.fd = fd;
            }
            o.seen = true;
            continue;
        }
        const fd = openSubscriber(dir.handle, entry.name);
        if (fd < 0) continue;
        // No reader yet: do not occupy a slot (the named pipe may be stale).
        var placed = false;
        for (outlets) |*o| {
            if (!o.used) {
                o.* = .{ .used = true, .seen = true, .fd = fd, .name_len = entry.name.len };
                @memcpy(o.name[0..entry.name.len], entry.name);
                placed = true;
                break;
            }
        }
        if (!placed) _ = linux.close(fd);
    }
    for (outlets) |*o| {
        if (o.used and !o.seen and o.fd < 0) o.* = .{};
    }
}

/// Copy one capture stream to the primary FIFO and every live subscriber FIFO in
/// `dir_path`. `input_fd` is normally stdin (a FIFO that may briefly have no writer);
/// a zero read is treated as a pause, not end of stream. `stop` ends the loop.
pub fn run(
    io: Io,
    allocator: std.mem.Allocator,
    primary_path: []const u8,
    dir_path: []const u8,
    attach_path: []const u8,
    input_fd: i32,
    stop: *std.atomic.Value(bool),
) !u8 {
    // A closed outlet must never terminate the broadcast.
    var sigact: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = std.mem.zeroes(linux.sigset_t),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.PIPE, &sigact, null);
    const path_z: [:0]const u8 = try allocator.dupeSentinel(u8, primary_path, 0);
    defer allocator.free(path_z);
    const attach_z: [:0]const u8 = try allocator.dupeSentinel(u8, attach_path, 0);
    defer allocator.free(attach_z);
    setAttached(attach_z, false);
    var primary: Primary = .{ .path = path_z, .attach_path = attach_z };
    const thread = std.Thread.spawn(.{}, primaryWorker, .{&primary}) catch null;
    defer {
        primary.stop.store(true, .release);
        if (thread) |t| t.join();
    }
    const outlets = try allocator.alloc(Outlet, max_outlets);
    defer allocator.free(outlets);
    for (outlets) |*o| o.* = .{};

    var buf: [4096]u8 = undefined;
    while (!stop.load(.acquire)) {
        const rc = linux.read(input_fd, buf[0..].ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    sleepMs(10);
                    continue;
                }
                const chunk = buf[0..rc];
                scanOutlets(io, outlets, dir_path);
                writePrimary(&primary, chunk);
                for (outlets) |*o| {
                    if (o.fd < 0) continue;
                    if (!writeAllFd(o.fd, chunk)) {
                        _ = linux.close(o.fd);
                        o.fd = -1;
                    }
                }
            },
            .INTR => continue,
            else => sleepMs(10),
        }
    }
    for (outlets) |*o| {
        if (o.fd >= 0) _ = linux.close(o.fd);
    }
    return 0;
}
