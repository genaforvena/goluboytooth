//! `goluboytooth DEVICES.json`: keep the speaker named in the site file connected.
//!
//! `goluboytooth --once DEVICES.json [STATUS_FILE]` runs one pass, prints the speaker state and
//! exits instead of looping.
//!
//! The desired state is that file:
//!
//!     {"speaker": {"address": "..", "wanted": true}}
//!
//! `wanted` may be left out (it defaults to true). The file is read again on every pass, so editing
//! it takes effect without a restart. A file that cannot be read changes nothing: the loop reports
//! UNKNOWN and touches no link. A line is printed when the status changes; it never carries the
//! address.
const std = @import("std");
const bluez = @import("bluez.zig");
const reconcile = @import("reconcile.zig");

pub const Speaker = struct {
    address: []const u8,
    wanted: bool = true,
};

pub fn parse(arena: std.mem.Allocator, text: []const u8) !Speaker {
    const Site = struct { speaker: Speaker };
    const site = try std.json.parseFromSliceLeaky(Site, arena, text, .{ .ignore_unknown_fields = true });
    if (site.speaker.address.len != 17) return error.BadAddress;
    return site.speaker;
}

/// The status as a person reads it. A speaker that cannot be reached may be off, far away or busy:
/// which of these, and so its state, is UNKNOWN.
fn words(status: reconcile.Status) []const u8 {
    return switch (status) {
        .unreachable_ => "UNKNOWN (unreachable)",
        .unknown => "UNKNOWN (BlueZ or the site file cannot be read)",
        else => @tagName(status),
    };
}

/// The one word the audio service checks. Anything other than `connected` keeps audio in the ring.
fn statusLine(status: reconcile.Status) []const u8 {
    return switch (status) {
        .connected => "connected\n",
        else => "not-connected\n",
    };
}

/// What the loop talks to: BlueZ for the facts, the site file for the wish.
const House = struct {
    io: std.Io,
    file: []const u8,
    /// Where the network audio service reads whether the speaker link is up.
    status_file: ?[]const u8 = null,
    bluez: bluez.Bluez,
    out: *std.Io.Writer,
    said: ?reconcile.Status = null,
    text: [4096]u8 = undefined,
    memory: [8192]u8 = undefined,
    address: [17]u8 = undefined,

    /// An unreadable site file is an error: then nothing is known and nothing is touched.
    pub fn wanted(h: *House) !bool {
        var arena: std.heap.FixedBufferAllocator = .init(&h.memory);
        const text = try std.Io.Dir.cwd().readFile(h.io, h.file, &h.text);
        const speaker = try parse(arena.allocator(), text);
        h.address = speaker.address[0..17].*;
        h.bluez.address = &h.address;
        return speaker.wanted;
    }

    pub fn observe(h: *House) !reconcile.Observed {
        return h.bluez.observe();
    }

    pub fn connect(h: *House) !void {
        return h.bluez.connect();
    }

    pub fn report(h: *House, status: reconcile.Status) !void {
        // Written on every pass, not only when the printed status changes, so a stale file heals
        // within one pause and a concurrent reader can never stay stuck on a partial write.
        var write_failed = false;
        if (h.status_file) |path| {
            const text = statusLine(status);
            std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = text }) catch {
                write_failed = true;
            };
        }
        if (h.said != status) {
            h.said = status;
            h.out.print("speaker: {s}\n", .{words(status)}) catch {};
            h.out.flush() catch {};
        }
        if (write_failed) return error.StatusFileWriteFailed;
    }

    pub fn sleep(h: *House, seconds: u32) !void {
        return h.bluez.sleep(seconds);
    }
};

pub const Invocation = struct {
    once: bool,
    file: []const u8,
    status_file: ?[]const u8,
};

/// `goluboytooth [--once] DEVICES.json [STATUS_FILE]`. Null means the arguments are unusable.
pub fn invocation(args: []const []const u8) ?Invocation {
    var at: usize = 1;
    var once = false;
    if (at < args.len and std.mem.eql(u8, args[at], "--once")) {
        once = true;
        at += 1;
    }
    const rest = args.len - at;
    if (rest != 1 and rest != 2) return null;
    // A flag is never a path: `--help`, `--version` and the like print usage and exit instead of
    // running the loop with a missing site file.
    if (std.mem.startsWith(u8, args[at], "-")) return null;
    if (rest == 2 and std.mem.startsWith(u8, args[at + 1], "-")) return null;
    return .{ .once = once, .file = args[at], .status_file = if (rest == 2) args[at + 1] else null };
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const call = invocation(args) orelse {
        try stdout.interface.writeAll("usage: goluboytooth [--once] DEVICES.json [STATUS_FILE]\n");
        try stdout.interface.flush();
        return 3;
    };
    const replies = try init.arena.allocator().alloc(u8, 256 * 1024);
    var house: House = .{
        .io = init.io,
        .file = call.file,
        .status_file = call.status_file,
        .bluez = .{ .io = init.io, .address = "", .buf = replies },
        .out = &stdout.interface,
    };
    if (call.once) {
        reconcile.once(&house) catch return 1;
        return 0;
    }
    reconcile.run(&house);
    return 0;
}

test "one-shot and loop arguments are parsed, bad arguments are refused" {
    const looped = invocation(&.{ "goluboytooth", "devices.json" }).?;
    try std.testing.expect(!looped.once);
    try std.testing.expectEqualStrings("devices.json", looped.file);
    try std.testing.expect(looped.status_file == null);
    const one = invocation(&.{ "goluboytooth", "--once", "devices.json", "link-status" }).?;
    try std.testing.expect(one.once);
    try std.testing.expectEqualStrings("devices.json", one.file);
    try std.testing.expectEqualStrings("link-status", one.status_file.?);
    try std.testing.expect(invocation(&.{"goluboytooth"}) == null);
    try std.testing.expect(invocation(&.{ "goluboytooth", "--once" }) == null);
    try std.testing.expect(invocation(&.{ "goluboytooth", "--once", "a", "b", "c" }) == null);
    try std.testing.expect(invocation(&.{ "goluboytooth", "a", "b", "c" }) == null);
    try std.testing.expect(invocation(&.{ "goluboytooth", "--help" }) == null);
    try std.testing.expect(invocation(&.{ "goluboytooth", "--version" }) == null);
    try std.testing.expect(invocation(&.{ "goluboytooth", "--once", "--help" }) == null);
    try std.testing.expect(invocation(&.{ "goluboytooth", "devices.json", "--status" }) == null);
}

test "a status file that cannot be written is an error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &dir_buf);
    const dir = dir_buf[0..n];
    const missing = try std.fs.path.join(std.testing.allocator, &.{ dir, "no-such-dir", "status" });
    defer std.testing.allocator.free(missing);
    var out_buf: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var house: House = .{
        .io = io,
        .file = "unused",
        .status_file = missing,
        .bluez = .{ .io = io, .address = "", .buf = &.{} },
        .out = &out,
    };
    try std.testing.expectError(error.StatusFileWriteFailed, house.report(.not_bonded));
    try std.testing.expectEqualStrings("speaker: not_bonded\n", out_buffered(&out));
}

test "one pass with an unreadable site file fails without touching the status file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "status", .data = "connected\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.json", .data = "{not json" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad-address.json", .data = "{\"speaker\": {\"address\": \"\"}}" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &dir_buf);
    const dir = dir_buf[0..n];
    const status = try std.fs.path.join(std.testing.allocator, &.{ dir, "status" });
    defer std.testing.allocator.free(status);
    for ([_][]const u8{ "missing.json", "bad.json", "bad-address.json" }) |name| {
        const devices = try std.fs.path.join(std.testing.allocator, &.{ dir, name });
        defer std.testing.allocator.free(devices);
        var out_buf: [128]u8 = undefined;
        var out = std.Io.Writer.fixed(&out_buf);
        var house: House = .{
            .io = io,
            .file = devices,
            .status_file = status,
            .bluez = .{ .io = io, .address = "", .buf = &.{} },
            .out = &out,
        };
        var failed = false;
        reconcile.once(&house) catch {
            failed = true;
        };
        try std.testing.expect(failed);
        const kept = try tmp.dir.readFileAlloc(io, "status", std.testing.allocator, .limited(128));
        defer std.testing.allocator.free(kept);
        try std.testing.expectEqualStrings("connected\n", kept);
    }
}

fn out_buffered(w: *std.Io.Writer) []const u8 {
    return w.buffered();
}

test "the desired state is read from the site file" {
    var memory: [4096]u8 = undefined;
    var arena: std.heap.FixedBufferAllocator = .init(&memory);
    const a = arena.allocator();
    const on = try parse(a,
        \\{"speaker": {"address": "made-up-17-chars.", "model": "any"}}
    );
    try std.testing.expect(on.wanted);
    const off = try parse(a,
        \\{"speaker": {"address": "made-up-17-chars.", "wanted": false}}
    );
    try std.testing.expect(!off.wanted);
    try std.testing.expectError(error.BadAddress, parse(a, "{\"speaker\": {\"address\": \"\"}}"));
    try std.testing.expectError(error.MissingField, parse(a, "{}"));
}

test "the status file says connected only for a connected speaker" {
    try std.testing.expectEqualStrings("connected\n", statusLine(.connected));
    for ([_]reconcile.Status{ .idle, .unreachable_, .adapter_off, .not_bonded, .unknown }) |s| {
        try std.testing.expectEqualStrings("not-connected\n", statusLine(s));
    }
}

test "a speaker that cannot be seen is shown as UNKNOWN" {
    try std.testing.expect(std.mem.startsWith(u8, words(.unreachable_), "UNKNOWN"));
    try std.testing.expect(std.mem.startsWith(u8, words(.unknown), "UNKNOWN"));
    try std.testing.expectEqualStrings("connected", words(.connected));
}
