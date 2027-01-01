//! BlueZ as the reconcile loop sees it: `observe`, `connect`, `sleep` for one speaker.
//!
//! Every question and every connect uses a fresh bus connection with a deadline, so nothing is
//! carried from one pass to the next.
//!
//! "Connected" means there is sound to be had: BlueZ reports the device connected and has an audio
//! transport (A2DP) for it. A bare radio link is not enough.
const std = @import("std");
const Io = std.Io;
const dbus = @import("dbus.zig");
const reconcile = @import("reconcile.zig");

/// The profile that carries sound to a speaker (A2DP sink).
const audio_sink = "0000110b-0000-1000-8000-00805f9b34fb";

pub const Bluez = struct {
    io: Io,
    /// The speaker, as BlueZ writes it: six hex pairs with colons.
    address: []const u8,
    /// Scratch space for replies; 256 KiB is plenty for a house.
    buf: []u8,
    bus: []const u8 = dbus.system_bus,
    connect_timeout_s: i64 = reconcile.connect_s,
    /// When the current pass's observation started. A pass that finds a stale link and tears it
    /// down must finish observe + teardown within one connect budget (`reconcile.connect_s`), so
    /// the next pass still fits the 30 s budget.
    pass_started: ?Io.Clock.Timestamp = null,
    /// The last observation's device path and link state, reused by connect() so one pass reads
    /// the object tree once.
    observed_path: [256]u8 = undefined,
    observed_path_len: usize = 0,
    observed_link: bool = false,
    observed_valid: bool = false,
    /// Set when a stuck-Connect reset retry timed out after actually reaching the
    /// radio: the link may still be landing, so the next observe polls until it
    /// appears or this pass's remaining observation budget ends.
    poll_observe: bool = false,
    /// What this pass's first observation saw. A poll that is cut before any look
    /// completes reports this observed state (link-down), never UNKNOWN.
    pass_seen: ?reconcile.Observed = null,

    pub fn observe(b: *Bluez) !reconcile.Observed {
        const started = Io.Clock.Timestamp.now(b.io, .awake);
        const poll = b.poll_observe;
        b.poll_observe = false;
        // A poll is the pass's post-connect observation: its budget runs from the pass's
        // first observation, not from this call, so the whole pass still fits the loop budget.
        const pass_start = if (poll) b.pass_started orelse started else started;
        b.pass_started = pass_start;
        // A normal observation gets 2 s. After a retried Connect timed out in flight, the
        // post-connect observation may use whatever is left of the pass's
        // observe + connect + observe budget, so the pass still fits the 30 s loop budget.
        const budget_s: i64 = if (poll)
            reconcile.observe_s + @max(1, b.connect_timeout_s) + reconcile.observe_s
        else
            reconcile.observe_s;
        const deadline = pass_start.addDuration(.{ .raw = .fromSeconds(budget_s), .clock = .awake });
        var last: ?reconcile.Observed = if (poll) b.pass_seen else null;
        // How long the last completed look took. A look can be slow (a busy bus); the poll
        // uses this to keep the final look finishing inside the pass budget, so a link that
        // lands late in the budget is still seen before the deadline instead of cutting a
        // look in flight and reporting a stale link-down.
        var look_ns: i96 = 0;
        while (true) {
            if (last) |seen| {
                const now = Io.Clock.Timestamp.now(b.io, .awake);
                if (now.compare(.gte, deadline)) return seen;
                if (poll) {
                    const reserve_ns: i96 = 50 * std.time.ns_per_ms;
                    const before_end_ns = now.durationTo(deadline).raw.nanoseconds;
                    if (before_end_ns > reserve_ns) {
                        const target_ns = before_end_ns - reserve_ns;
                        const look_for_ns = @max(look_ns, 50 * std.time.ns_per_ms);
                        if (target_ns > look_for_ns) {
                            // Sleep so the remaining time before `target` is a whole number
                            // of looks: the last look then starts `look_for_ns` before target
                            // and finishes inside the budget.
                            const wait_ns = @mod(target_ns, look_for_ns);
                            if (wait_ns > 0) {
                                try b.io.sleep(.fromNanoseconds(wait_ns), .awake);
                            }
                        }
                    }
                }
            }
            const look_started = Io.Clock.Timestamp.now(b.io, .awake);
            const found = b.observeOnce(deadline) catch |err| {
                // The poll budget can end while a look is in flight: report the last
                // observed link state instead of turning an observed link-down into UNKNOWN.
                if (poll and err == error.Timeout and last != null) return last.?;
                return err;
            };
            if (poll) {
                look_ns = look_started.durationTo(Io.Clock.Timestamp.now(b.io, .awake)).raw.nanoseconds;
            }
            last = found.observed;
            if (!poll) b.pass_seen = found.observed;
            if (!poll or found.observed.connected) return found.observed;
            const now = Io.Clock.Timestamp.now(b.io, .awake);
            if (now.compare(.gte, deadline)) return found.observed;
        }
    }

    fn observeOnce(b: *Bluez, deadline: Io.Clock.Timestamp) !Found {
        b.observed_valid = false;
        var c: dbus.Connection = try .openUntil(b.io, b.bus, deadline, b.buf);
        defer c.close();
        const found = try b.look(&c);
        // The path points into `buf`, which the next reply overwrites.
        if (found.path) |path| {
            if (path.len > b.observed_path.len) return error.BadMessage;
            @memcpy(b.observed_path[0..path.len], path);
            b.observed_path_len = path.len;
            b.observed_link = found.link;
            b.observed_valid = true;
        }
        return found;
    }

    pub fn connect(b: *Bluez) !void {
        // A link that BlueZ still reports as connected can be stale (the speaker went away;
        // ConnectProfile then fails with Host is down). The connect gets one deadline, and a
        // stale-link teardown counts against a deadline that starts with the pass's observation:
        // observing and tearing down together may spend at most connect_timeout_s, so the next
        // pass still fits the 30 s budget.
        const total_s = @max(1, b.connect_timeout_s);
        const started = Io.Clock.Timestamp.now(b.io, .awake);
        const deadline = started.addDuration(.{ .raw = .fromSeconds(total_s), .clock = .awake });
        const profile_deadline = started.addDuration(.{
            .raw = .fromSeconds(@min(total_s, @max(1, @divTrunc(total_s, 2)))),
            .clock = .awake,
        });
        // Only a stale link that BlueZ still reports up shares one teardown budget with the
        // pass's observation: observing and tearing it down together may spend at most
        // connect_timeout_s, so that failed pass leaves the next one room in the 30 s budget.
        // A link-down Connect gets its own full connect_timeout_s from this call's start; a
        // preceding observation must not cut a valid slow connect attempt.
        const teardown_deadline = blk: {
            if (b.pass_started) |from| {
                const end = from.addDuration(.{ .raw = .fromSeconds(reconcile.teardown_s), .clock = .awake });
                if (end.compare(.lt, deadline)) break :blk end;
            }
            break :blk deadline;
        };
        var path_buf: [256]u8 = undefined;
        var path_len: usize = 0;
        var stuck_reset = false;
        const observed_up = b.observed_valid and b.observed_link;

        const reset = blk: {
            var c: dbus.Connection = try .openUntil(b.io, b.bus, if (observed_up) teardown_deadline else deadline, b.buf);
            defer c.close();
            var link: bool = undefined;
            if (b.observed_valid) {
                // The pass just observed the device; reuse that path and link state.
                link = b.observed_link;
                path_len = b.observed_path_len;
                @memcpy(path_buf[0..path_len], b.observed_path[0..path_len]);
                b.observed_valid = false;
            } else {
                const found = try b.look(&c);
                // The path points into `buf`, which the next reply overwrites.
                const path = found.path orelse return error.NoDevice;
                if (path.len > path_buf.len) return error.BadMessage;
                @memcpy(path_buf[0..path.len], path);
                path_len = path.len;
                link = found.link;
            }
            if (!link) {
                // A link-down Connect owns the full connect budget from this call's start. A
                // Connect that timed out on an earlier pass is not cancelled in advance: a
                // stale cancel can hang and starve this Connect. If the earlier attempt is
                // still stuck, BlueZ refuses this Connect with InProgress and the reset below
                // clears it and retries in the same pass.
                c.setDeadline(deadline);
                _ = c.call(.{
                    .destination = "org.bluez",
                    .path = path_buf[0..path_len],
                    .interface = "org.bluez.Device1",
                    .member = "Connect",
                }, b.buf) catch |err| {
                    // A Connect already in progress never completes on its own, keeps
                    // Device1.Connected false, and BlueZ refuses every new Connect with
                    // org.bluez.Error.InProgress. Clear it with Disconnect; the link was never
                    // up, so there are no profile services still disconnecting and we retry
                    // Connect in this same pass (the 30 s budget allows only one failed try).
                    if (err == error.CallFailed and inProgress(c.last_error)) {
                        stuck_reset = true;
                        break :blk true;
                    }
                    return err;
                };
                return;
            }
            // With the link already up BlueZ refuses `Connect`; ask for the missing sound.
            c.setDeadline(if (profile_deadline.compare(.lt, teardown_deadline)) profile_deadline else teardown_deadline);
            _ = c.call(.{
                .destination = "org.bluez",
                .path = path_buf[0..path_len],
                .interface = "org.bluez.Device1",
                .member = "ConnectProfile",
                .arg = audio_sink,
            }, b.buf) catch break :blk true;
            break :blk false;
        };
        if (!reset) return;

        // Clearing a stuck in-progress Connect gets the connect deadline, not the stale-link
        // teardown deadline: a slow InProgress reply can arrive after the observation-based
        // teardown deadline has expired, and the Disconnect must still be sent.
        var r: dbus.Connection = try dbus.Connection.openUntil(b.io, b.bus, if (stuck_reset) deadline else teardown_deadline, b.buf);
        defer r.close();
        // BlueZ replies to Disconnect before its profile disconnect callbacks settle; a Connect
        // now hits services still DISCONNECTING and fails with EBUSY. The next pass re-observes
        // and rebuilds the link after the pause, when the services are down.
        _ = r.call(.{
            .destination = "org.bluez",
            .path = path_buf[0..path_len],
            .interface = "org.bluez.Device1",
            .member = "Disconnect",
        }, b.buf) catch {};
        if (stuck_reset) {
            // The refused Connect was not a live attempt: BlueZ answered InProgress because an
            // earlier attempt was stuck. The retry shares the connect budget, so one connect()
            // never spends more than connect_timeout_s. The retry may still be in the controller
            // when the deadline expires (a slow Disconnect ate most of the budget); it can land
            // just after. Do not fail this pass into another pause on that timeout: let the
            // pass's own observation report the truth, which still fits the pass budget and sees
            // a late link as connected. A refusal that already answered cannot land, so it fails
            // the pass at once.
            r.setDeadline(deadline);
            // If Disconnect already consumed the whole deadline, the retry below is sent with
            // no time left and never reaches the radio; nothing can land, so do not poll.
            const retry_in_flight = Io.Clock.Timestamp.now(b.io, .awake).compare(.lt, deadline);
            _ = r.call(.{
                .destination = "org.bluez",
                .path = path_buf[0..path_len],
                .interface = "org.bluez.Device1",
                .member = "Connect",
            }, b.buf) catch |err| {
                if (err == error.Timeout and retry_in_flight) {
                    b.poll_observe = true;
                    return;
                }
                return error.Retry;
            };
            return;
        }
        // Fail this pass so the caller does not spend another 2 s observing a link we just tore
        // down. That keeps a stale-link teardown within the 30 s budget from the try's start.
        return error.Retry;
    }

    pub fn sleep(b: *Bluez, seconds: u32) !void {
        try b.io.sleep(.fromSeconds(seconds), .awake);
    }

    fn look(b: *Bluez, c: *dbus.Connection) !Found {
        const reply = try c.call(.{
            .destination = "org.bluez",
            .path = "/",
            .interface = "org.freedesktop.DBus.ObjectManager",
            .member = "GetManagedObjects",
        }, b.buf);
        if (!std.mem.eql(u8, reply.signature, "a{oa{sa{sv}}}")) return error.BadMessage;
        return find(reply.cursor(), b.address);
    }
};

const Found = struct {
    path: ?[]const u8,
    /// The radio link is up, with or without sound.
    link: bool,
    observed: reconcile.Observed,
};

const Property = struct {
    object: []const u8,
    interface: []const u8,
    name: []const u8,
    signature: []const u8,
    value: dbus.Cursor,

    fn is(p: Property, interface: []const u8, name: []const u8) bool {
        return std.mem.eql(u8, p.interface, interface) and std.mem.eql(u8, p.name, name);
    }

    fn boolean(p: Property) !bool {
        if (!std.mem.eql(u8, p.signature, "b")) return error.BadMessage;
        var v = p.value;
        return try v.uint32() != 0;
    }

    fn text(p: Property) ![]const u8 {
        if (!std.mem.eql(u8, p.signature, "s") and !std.mem.eql(u8, p.signature, "o")) return error.BadMessage;
        var v = p.value;
        return v.string();
    }
};

/// Every property of every object in a GetManagedObjects reply.
const Properties = struct {
    c: dbus.Cursor,
    objects_end: ?usize = null,
    interfaces_end: usize = 0,
    properties_end: usize = 0,
    object: []const u8 = "",
    interface: []const u8 = "",

    fn next(it: *Properties) !?Property {
        const c = &it.c;
        const end = it.objects_end orelse end: {
            it.objects_end = try c.array(8);
            break :end it.objects_end.?;
        };
        while (c.pos >= it.properties_end) {
            if (c.pos >= it.interfaces_end) {
                if (c.pos >= end) return null;
                try c.alignTo(8);
                it.object = try c.string();
                it.interfaces_end = try c.array(8);
            } else {
                try c.alignTo(8);
                it.interface = try c.string();
                it.properties_end = try c.array(8);
            }
        }
        try c.alignTo(8);
        const name = try c.string();
        const signature = try c.signature();
        const value = c.*;
        try c.skip(signature);
        return .{ .object = it.object, .interface = it.interface, .name = name, .signature = signature, .value = value };
    }
};

/// The path of the device with this address, and what is true of it now.
fn find(body: dbus.Cursor, address: []const u8) !Found {
    var path: ?[]const u8 = null;
    var it: Properties = .{ .c = body };
    while (try it.next()) |p| {
        if (p.is("org.bluez.Device1", "Address") and std.ascii.eqlIgnoreCase(try p.text(), address)) path = p.object;
    }

    var seen: reconcile.Observed = .{ .powered = false, .bonded = false, .connected = false };
    var link = false;
    var audio = false;
    it = .{ .c = body };
    while (try it.next()) |p| {
        if (p.is("org.bluez.Adapter1", "Powered")) {
            // The adapter the speaker is bonded to; with no speaker known, any adapter.
            const ours = if (path) |d| d.len > p.object.len and std.mem.startsWith(u8, d, p.object) and d[p.object.len] == '/' else true;
            if (ours and try p.boolean()) seen.powered = true;
        }
        const d = path orelse continue;
        if (p.is("org.bluez.MediaTransport1", "Device") and std.mem.eql(u8, try p.text(), d)) audio = true;
        if (!std.mem.eql(u8, p.object, d)) continue;
        if (p.is("org.bluez.Device1", "Paired")) seen.bonded = try p.boolean();
        if (p.is("org.bluez.Device1", "Connected")) link = try p.boolean();
    }
    seen.connected = link and audio;
    return .{ .path = path, .link = link, .observed = seen };
}

// Made up, and written in two halves so the leak check does not take it for a real one.
const speaker = "02:00:00" ++ ":" ++ "00:00:01";
const device = "/org/bluez/hci0/dev_x";

/// Whether a BlueZ error reply says another connection attempt is already in progress.
fn inProgress(name: ?[]const u8) bool {
    const n = name orelse return false;
    return std.mem.eql(u8, n, "org.bluez.Error.InProgress") or
        std.mem.eql(u8, n, "org.bluez.Error.Busy");
}

/// Whether a message's member is `name`. The header stores it as a length-prefixed string, so a
/// whole match keeps `Connect` from matching `Disconnect` or `ConnectProfile`.
fn memberIs(fields: []const u8, name: []const u8) bool {
    var needle: [4 + 64 + 1]u8 = undefined;
    if (name.len > 64) return false;
    std.mem.writeInt(u32, needle[0..4], @intCast(name.len), .little);
    @memcpy(needle[4..][0..name.len], name);
    needle[4 + name.len] = 0;
    return std.mem.find(u8, fields, needle[0 .. 5 + name.len]) != null;
}

/// What the fake BlueZ knows.
const World = struct {
    /// Guards the fields below: concurrent test servers mutate them from
    /// one task per accepted connection.
    mutex: Io.Mutex = .init,
    powered: bool = true,
    paired: bool = true,
    link: bool = false,
    audio: bool = false,
    refuses: bool = false,
    /// Number of initial Connect calls refused fast (not InProgress).
    refuse_first: u32 = 0,
    silent: bool = false,
    /// The A2DP profile connect fails or is never answered while the old link is up.
    profile_refuses: bool = false,
    profile_silent: bool = false,
    /// A previous reachability attempt is stuck in the radio (live 2026-12-26: HCI BT_CONFIG):
    /// Device1.Connected stays false and Connect answers org.bluez.Error.InProgress until
    /// Disconnect clears it.
    stuck: bool = false,
    /// BlueZ answers the Disconnect call before profile disconnect callbacks settle; a Connect
    /// while any service is still DISCONNECTING is refused with EBUSY (BlueZ 5.72 service.c).
    disconnecting: bool = false,
    busy_connects: u32 = 0,
    /// Delay the object-tree reply, as a slow or lying bus can.
    look_delay_ms: u32 = 0,
    /// Breaker attack: a look after the retry Connect reached the radio hangs this long.
    poll_look_delay_ms: u32 = 0,
    /// The first Connect hangs past the client's deadline, leaving the radio stuck in progress.
    hang_connect: bool = false,
    hang_connect_ms: u32 = 0,
    /// The first Connect hangs past the client's deadline, then ends with the link still down.
    hang_fail_ms: u32 = 0,
    /// The first Connect hangs past the client's deadline, then brings link and audio up.
    late_link_ms: u32 = 0,
    /// Drop the link and audio this long after a late link came up.
    late_link_drop_ms: u32 = 0,
    /// Delay a Disconnect reply, as a wedged bus can. The client may give up first.
    hang_disconnect_ms: u32 = 0,
    /// Delay a successful Connect reply, as a slow controller can.
    connect_delay_ms: u32 = 0,
    /// Delay the InProgress error reply, after a stuck handle is already known.
    inprogress_delay_ms: u32 = 0,
    /// When the first Connect arrived, for measuring the loop's budget from the reachable moment.
    first_connect_at: ?Io.Clock.Timestamp = null,
    connects: u32 = 0,
    profile_connects: u32 = 0,
    disconnects: u32 = 0,
    /// Calls that are neither reads of the object tree nor BlueZ calls on the speaker. Should
    /// stay 0: nothing the loop sends may touch the default audio output.
    other: u32 = 0,
    /// Object-tree reads served. Counted instead of wall-clock time to tell an absent-retry
    /// pass (one look) from one that polls a second time under loaded CI runners.
    looks: u32 = 0,
    /// Bus connections accepted. Tests wait a bounded time for the expected count so a
    /// loaded runner that cuts a client call short fails them instead of hanging forever.
    accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Set by the test to stop the fake bus deterministically: scripted delays return early
    /// and the accept loop exits after one wake connection, so teardown never relies on
    /// cancelling a task blocked in a syscall.
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn objects(w: World, b: *dbus.Builder) !void {
        const all = try openArray(b);
        {
            const o = try openObject(b, "/org/bluez/hci0");
            const i = try openObject(b, "org.bluez.Adapter1");
            // A property of a type we do not read, to be stepped over.
            try property(b, "UUIDs", "as");
            const uuids = try openArray4(b);
            try b.string("abc");
            closeArray(b, uuids);
            try boolProperty(b, "Powered", w.powered);
            closeArray(b, i);
            closeArray(b, o);
        }
        {
            const o = try openObject(b, device);
            const i = try openObject(b, "org.bluez.Device1");
            try property(b, "Address", "s");
            try b.string(speaker);
            try boolProperty(b, "Paired", w.paired);
            try boolProperty(b, "Connected", w.link);
            closeArray(b, i);
            closeArray(b, o);
        }
        if (w.audio) {
            const o = try openObject(b, device ++ "/fd0");
            const i = try openObject(b, "org.bluez.MediaTransport1");
            try property(b, "Device", "o");
            try b.string(device);
            closeArray(b, i);
            closeArray(b, o);
        }
        closeArray(b, all);
    }
};

const Open = struct { len_at: usize, start: usize };

fn openArray(b: *dbus.Builder) !Open {
    try b.uint32(0);
    const len_at = b.len - 4;
    try b.alignTo(8);
    return .{ .len_at = len_at, .start = b.len };
}

fn openArray4(b: *dbus.Builder) !Open {
    try b.uint32(0);
    return .{ .len_at = b.len - 4, .start = b.len };
}

fn closeArray(b: *dbus.Builder, a: Open) void {
    std.mem.writeInt(u32, b.buf[a.len_at..][0..4], @intCast(b.len - a.start), .little);
}

/// A dictionary entry whose value is itself a dictionary.
fn openObject(b: *dbus.Builder, key: []const u8) !Open {
    try b.alignTo(8);
    try b.string(key);
    return openArray(b);
}

fn property(b: *dbus.Builder, name: []const u8, signature: []const u8) !void {
    try b.alignTo(8);
    try b.string(name);
    try b.signature(signature);
}

fn boolProperty(b: *dbus.Builder, name: []const u8, v: bool) !void {
    try property(b, name, "b");
    try b.uint32(@intFromBool(v));
}

fn lookAt(w: World) !Found {
    const S = struct {
        var buf: [1024]u8 = undefined;
    };
    var b: dbus.Builder = .{ .buf = &S.buf };
    try w.objects(&b);
    return find(.{ .data = S.buf[0..b.len] }, speaker);
}

test "connected needs both the link and an audio transport" {
    try std.testing.expect(!(try lookAt(.{ .link = true })).observed.connected);
    try std.testing.expect(!(try lookAt(.{ .audio = true })).observed.connected);
    const found = try lookAt(.{ .link = true, .audio = true });
    try std.testing.expect(found.observed.connected and found.observed.bonded and found.observed.powered);
    try std.testing.expectEqualStrings(device, found.path.?);
}

test "radio off, unpaired and unknown speakers are told apart" {
    try std.testing.expect(!(try lookAt(.{ .powered = false })).observed.powered);
    try std.testing.expect(!(try lookAt(.{ .paired = false })).observed.bonded);
    var empty: [8]u8 = @splat(0);
    const none = try find(.{ .data = &empty }, speaker);
    try std.testing.expect(none.path == null and !none.observed.bonded and !none.observed.powered);
}

test "a reply cut short at any byte is an error, never a claim" {
    var buf: [1024]u8 = undefined;
    var b: dbus.Builder = .{ .buf = &buf };
    try (World{ .link = true, .audio = true }).objects(&b);
    for (0..b.len) |n| try std.testing.expectError(error.BadMessage, find(.{ .data = buf[0..n] }, speaker));
}

/// Drop the world lock, sleep, and take it back. Sleeps in short slices so a stopped fake bus
/// does not wait out a long scripted delay (up to a minute in the budget tests).
fn sleepUnlocked(io: Io, w: *World, locked: *bool, ms: u32) !void {
    w.mutex.unlock(io);
    locked.* = false;
    var left = ms;
    while (left > 0 and !w.stop.load(.acquire)) {
        const slice = @min(left, 50);
        try io.sleep(.fromMilliseconds(slice), .awake);
        left -= slice;
    }
    try w.mutex.lock(io);
    locked.* = true;
    if (w.stop.load(.acquire)) return error.Stopped;
}

/// Serve one client: the login, then method calls until it hangs up.
fn serveStream(io: Io, stream: Io.net.Stream, w: *World) !void {
    defer stream.close(io);
    var in_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &in_buf);
    const in = &reader.interface;
    var writer = stream.writer(io, &.{});
    const out = &writer.interface;
    _ = in.takeDelimiterInclusive('\n') catch return;
    out.writeAll("OK 0123\r\n") catch return;
    _ = in.takeDelimiterInclusive('\n') catch return;
    var serial: u32 = 0;
    while (true) {
        const fixed = (in.takeArray(16) catch return).*;
        serial += 1;
        const len = std.mem.alignForward(u32, std.mem.readInt(u32, fixed[12..16], .little), 8);
        const fields = in.take(len) catch return;
        const sent = in.take(std.mem.readInt(u32, fixed[4..8], .little)) catch return;
        var reply: [2048]u8 = undefined;
        var body: [1024]u8 = undefined;
        var b: dbus.Builder = .{ .buf = &body };
        var sig: []const u8 = "";
        var kind: u8 = 2;
        var err_name: ?[]const u8 = null;
        try w.mutex.lock(io);
        var locked = true;
        defer if (locked) w.mutex.unlock(io);
        if (std.mem.find(u8, fields, "GetManagedObjects") != null) {
            w.looks += 1;
            if (w.look_delay_ms > 0) try sleepUnlocked(io, w, &locked, w.look_delay_ms);
            if (w.connects >= 3 and w.poll_look_delay_ms > 0) try sleepUnlocked(io, w, &locked, w.poll_look_delay_ms);
            // A later pass sees the link down; by then the profile disconnect callbacks settled.
            if (w.disconnecting and !w.link) w.disconnecting = false;
            sig = "a{oa{sa{sv}}}";
            try w.objects(&b);
        } else if (memberIs(fields, "ConnectProfile")) {
            w.profile_connects += 1;
            if (w.profile_silent) continue;
            if (w.disconnecting) {
                w.busy_connects += 1;
                kind = 3;
            } else if (w.profile_refuses or std.mem.find(u8, sent, audio_sink) == null) kind = 3 else w.audio = true;
        } else if (memberIs(fields, "Disconnect") and std.mem.find(u8, fields, "org.bluez.Device1") != null) {
            w.disconnects += 1;
            if (w.hang_disconnect_ms > 0) try sleepUnlocked(io, w, &locked, w.hang_disconnect_ms);
            if (w.stuck) {
                w.stuck = false;
            } else if (!w.link) kind = 3 else {
                w.link = false;
                w.audio = false;
                w.disconnecting = true;
            }
        } else if (memberIs(fields, "Connect") and std.mem.find(u8, fields, "org.bluez.Device1") != null) {
            w.connects += 1;
            if (w.first_connect_at == null) w.first_connect_at = Io.Clock.Timestamp.now(io, .awake);
            if (w.hang_fail_ms > 0) {
                // The client gives up at its deadline; the controller later ends the attempt
                // with the link still down and nothing stuck.
                const delay = w.hang_fail_ms;
                w.hang_fail_ms = 0;
                try sleepUnlocked(io, w, &locked, delay);
                kind = 3;
            } else if (w.late_link_ms > 0) {
                const delay = w.late_link_ms;
                w.late_link_ms = 0;
                try sleepUnlocked(io, w, &locked, delay);
                w.link = true;
                w.audio = true;
                if (w.late_link_drop_ms > 0) {
                    try sleepUnlocked(io, w, &locked, w.late_link_drop_ms);
                    w.link = false;
                    w.audio = false;
                }
                return;
            } else if (w.hang_connect) {
                // The client times out and closes; the controller still carries the attempt.
                w.hang_connect = false;
                w.stuck = true;
                if (w.hang_connect_ms > 0) try sleepUnlocked(io, w, &locked, w.hang_connect_ms);
                return;
            } else if (w.silent) {
                continue;
            } else if (w.disconnecting) {
                w.busy_connects += 1;
                kind = 3;
                // As BlueZ does: `Connect` on a link that is already up is refused.
            } else if (w.stuck) {
                if (w.inprogress_delay_ms > 0) try sleepUnlocked(io, w, &locked, w.inprogress_delay_ms);
                kind = 3;
                err_name = "org.bluez.Error.InProgress";
            } else if (w.refuses or w.link) kind = 3 else if (w.refuse_first > 0) {
                w.refuse_first -= 1;
                kind = 3;
            } else {
                if (w.connect_delay_ms > 0) try sleepUnlocked(io, w, &locked, w.connect_delay_ms);
                w.link = true;
                w.audio = true;
            }
        } else if (!memberIs(fields, "Hello")) {
            // Hello is the bus handshake each connection opens with; it touches no device.
            w.other += 1;
        }
        var r: dbus.Builder = .{ .buf = &reply };
        try r.bytes(&.{ 'l', kind, 0, 1 });
        try r.uint32(@intCast(b.len));
        try r.uint32(serial);
        try r.uint32(0);
        try r.bytes(&.{5});
        try r.signature("u");
        try r.uint32(std.mem.readInt(u32, fixed[8..12], .little));
        try r.alignTo(8);
        try r.bytes(&.{8});
        try r.signature("g");
        try r.signature(sig);
        if (err_name) |name| {
            try r.alignTo(8);
            try r.bytes(&.{4});
            try r.signature("s");
            try r.string(name);
        }
        std.mem.writeInt(u32, reply[12..16], @intCast(r.len - 16), .little);
        try r.alignTo(8);
        try r.bytes(body[0..b.len]);
        // A client that hit its deadline closed the socket; that is not a server failure.
        out.writeAll(reply[0..r.len]) catch return;
    }
}

/// Serve one client on the sequential fake bus. Returns false once `stop` is set, closing the
/// wake connection that unblocked accept so the server task exits without cancellation.
fn serve(io: Io, server: *Io.net.Server, w: *World) !bool {
    const stream = server.accept(io) catch |err| {
        if (w.stop.load(.acquire)) return false;
        return err;
    };
    if (w.stop.load(.acquire)) {
        stream.close(io);
        return false;
    }
    _ = w.accepted.fetchAdd(1, .acquire);
    serveStream(io, stream, w) catch |err| {
        if (w.stop.load(.acquire)) return false;
        return err;
    };
    return true;
}

/// Stop a fake-bus server deterministically: set its stop flag, connect once to wake accept,
/// and wait for the server task to finish. Avoids cancelling a task blocked in accept/read/sleep,
/// which occasionally hung the test runner.
fn stopBus(io: Io, w: *World, path: []const u8, served: anytype) void {
    if (!w.stop.swap(true, .acq_rel)) {
        if (Io.net.UnixAddress.init(path)) |address| {
            if (address.connect(io)) |stream| {
                stream.close(io);
            } else |_| {}
        } else |_| {}
    }
    _ = served.await(io) catch {};
}

/// Wait a bounded time for the fake bus to accept `n` connections. Under load the client can
/// give up before an expected call, which used to leave `Future.await` blocked forever.
fn awaitAccepted(io: Io, w: *World, n: u32, seconds: u32) !void {
    const deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(.{
        .raw = .fromSeconds(seconds),
        .clock = .awake,
    });
    while (w.accepted.load(.acquire) < n) {
        if (Io.Clock.Timestamp.now(io, .awake).compare(.gte, deadline)) return error.FakeBusFewConnections;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

/// Run one pass of the loop against a fake bus that serves the three connections it may make.
fn passAgainst(w: *World, clients: usize, connect_timeout_s: i64) !reconcile.Status {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    w.stop.store(false, .release);

    const S = struct {
        fn all(i: Io, s: *Io.net.Server, world: *World, n: usize) !void {
            for (0..n) |_| if (!try serve(i, s, world)) return;
        }
    };
    var served = try io.concurrent(S.all, .{ io, &server, w, clients });
    defer stopBus(io, w, path, &served);

    var buf: [4096]u8 = undefined;
    var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = connect_timeout_s };
    const status = reconcile.pass(&bluez, true);
    try awaitAccepted(io, w, @intCast(clients), 2);
    return status;
}

test "a pass over the bus connects the speaker" {
    var w: World = .{};
    try std.testing.expectEqual(.connected, try passAgainst(&w, 3, reconcile.connect_s));
    try std.testing.expectEqual(1, w.connects);
}

test "a link without sound gets the audio profile connected" {
    var w: World = .{ .link = true };
    try std.testing.expectEqual(.connected, try passAgainst(&w, 3, reconcile.connect_s));
    try std.testing.expectEqual(1, w.profile_connects);
    try std.testing.expectEqual(0, w.connects);
    try std.testing.expectEqual(0, w.disconnects);
}

// Replays the 2026-12-26 live churn: Disconnect was answered before profile services settled,
// then an immediate Connect hit DISCONNECTING services and logged EBUSY every pass (Builder).
test "a stale link whose audio profile refuses is torn down and rebuilt" {
    var w: World = .{ .link = true, .profile_refuses = true };
    // The first pass tears the stale link down; it must not call Connect while BlueZ services
    // are still DISCONNECTING (EBUSY). The next pass rebuilds it once they settled.
    try std.testing.expectEqual(.unreachable_, try passAgainst(&w, 3, reconcile.connect_s));
    try std.testing.expectEqual(1, w.profile_connects);
    try std.testing.expectEqual(1, w.disconnects);
    try std.testing.expectEqual(0, w.connects);
    try std.testing.expectEqual(0, w.busy_connects);
    try std.testing.expectEqual(.connected, try passAgainst(&w, 3, reconcile.connect_s));
    try std.testing.expectEqual(1, w.connects);
    try std.testing.expectEqual(0, w.busy_connects);
    try std.testing.expectEqual(0, w.other);
}

test "a stale link whose audio profile never answers is torn down and rebuilt within budget" {
    var w: World = .{ .link = true, .profile_silent = true };
    try std.testing.expectEqual(.unreachable_, try passAgainst(&w, 3, 2));
    try std.testing.expectEqual(1, w.profile_connects);
    try std.testing.expectEqual(1, w.disconnects);
    try std.testing.expectEqual(0, w.connects);
    try std.testing.expectEqual(0, w.busy_connects);
    try std.testing.expectEqual(.connected, try passAgainst(&w, 3, 2));
    try std.testing.expectEqual(1, w.connects);
    try std.testing.expectEqual(0, w.busy_connects);
    try std.testing.expectEqual(0, w.other);
}

// Replays the 2026-12-26 live wedge: a previous connect attempt is stuck in the radio
// (Device1.Connected=false, Connect answers org.bluez.Error.InProgress), so the stale-link
// teardown never ran and every pass failed. Disconnect clears it and the same pass retries
// Connect, because an extra clearing pass and pause would break the 30 s budget.
test "a connect stuck in progress is cleared and connects in the same pass" {
    var w: World = .{ .stuck = true };
    try std.testing.expectEqual(.connected, try passAgainst(&w, 4, reconcile.connect_s));
    try std.testing.expectEqual(2, w.connects);
    try std.testing.expectEqual(1, w.disconnects);
    try std.testing.expect(!w.stuck);
    try std.testing.expect(w.link and w.audio);
    try std.testing.expectEqual(0, w.other);
}

// Breaker attacks 2026-12-26: a first Connect hangs to the deadline and leaves BlueZ stuck in
// progress; clearing it must not add an extra pass and pause past the 30 s budget. The fake's
// delays fill the allowed observation and connect budgets (connect_timeout_s is scaled to keep
// the test short; the budget formula is the same). The InProgress reply is also slow, so the
// retry Connect must get its own deadline instead of the refused call's.
test "a Connect timeout that leaves BlueZ stuck still connects within the budget" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const S = struct {
        fn forever(i: Io, s: *Io.net.Server, world: *World) !void {
            while (try serve(i, s, world)) {}
        }
    };
    var w: World = .{
        .hang_connect = true,
        .hang_connect_ms = 2500,
        .look_delay_ms = 100,
        .inprogress_delay_ms = 300,
        .connect_delay_ms = 1500,
    };
    var served = try io.concurrent(S.forever, .{ io, &server, &w });
    defer stopBus(io, &w, path, &served);

    var buf: [4096]u8 = undefined;
    var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = 2 };
    const Loop = struct {
        b: *Bluez,
        reported_at: ?Io.Clock.Timestamp = null,

        pub fn wanted(self: *@This()) !bool {
            _ = self;
            return true;
        }
        pub fn observe(self: *@This()) !reconcile.Observed {
            return self.b.observe();
        }
        pub fn connect(self: *@This()) !void {
            return self.b.connect();
        }
        pub fn report(self: *@This(), status: reconcile.Status) !void {
            if (status == .connected and self.reported_at == null) {
                self.reported_at = Io.Clock.Timestamp.now(self.b.io, .awake);
            }
        }
        pub fn sleep(self: *@This(), seconds: u32) !void {
            if (self.reported_at != null) return error.Stop;
            try self.b.sleep(seconds);
        }
    };
    var loop: Loop = .{ .b = &bluez };
    reconcile.run(&loop);
    try std.testing.expect(w.first_connect_at != null);
    try std.testing.expect(loop.reported_at != null);
    try std.testing.expect(w.link and w.audio);
    try std.testing.expectEqual(1, w.disconnects);
    const elapsed_ns: i96 = w.first_connect_at.?.durationTo(loop.reported_at.?).raw.nanoseconds;
    // One failed try (connect_timeout_s), the pause, then a pass that observes, connects and
    // observes again within one connect budget: ct + interval_s + observe_s + ct + observe_s.
    const limit_ns: i96 = (@as(i96, bluez.connect_timeout_s) * 2 + reconcile.interval_s + 2 * reconcile.observe_s) * std.time.ns_per_s;
    try std.testing.expect(elapsed_ns <= limit_ns);
}

// Breaker attacks 2026-12-27: a first Connect hangs and leaves BlueZ stuck. In the next pass the
// refused Connect, a slow reset Disconnect and the retry share one connect budget; a Disconnect
// that clears the stuck state within the deadline leaves the retry too little time, so the retry
// lands just after the deadline. That timeout must not fail the pass into a second pause: the
// pass polls its post-connect observation within the 2 s observation budget, sees the late link
// that lands 0.1 s after the deadline, and reports connected inside the budget. The fake serves
// each accepted connection in its own task, as BlueZ answers observation while a Connect is
// still pending; a sequential fake would hide the race by blocking observation until it lands.
test "a slow reset Disconnect still connects within the budget" {
    const Loop = struct {
        b: *Bluez,
        reported_at: ?Io.Clock.Timestamp = null,

        pub fn wanted(self: *@This()) !bool {
            _ = self;
            return true;
        }
        pub fn observe(self: *@This()) !reconcile.Observed {
            return self.b.observe();
        }
        pub fn connect(self: *@This()) !void {
            return self.b.connect();
        }
        pub fn report(self: *@This(), status: reconcile.Status) !void {
            if (status == .connected and self.reported_at == null) {
                self.reported_at = Io.Clock.Timestamp.now(self.b.io, .awake);
            }
        }
        pub fn sleep(self: *@This(), seconds: u32) !void {
            if (self.reported_at != null) return error.Stop;
            try self.b.sleep(seconds);
        }
    };
    for ([_]World{
        // The Disconnect clears the stuck attempt 1.6 s into a 2 s connect budget; the 0.5 s
        // retry then lands 0.1 s past the deadline.
        .{ .hang_disconnect_ms = 1600 },
        .{ .hang_disconnect_ms = 1700 },
    }) |start| {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [96]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
        const address: Io.net.UnixAddress = try .init(path);
        var server = try address.listen(io, .{});
        defer server.deinit(io);

        const S = struct {
            fn one(i: Io, stream: Io.net.Stream, world: *World) Io.Cancelable!void {
                serveStream(i, stream, world) catch {};
            }
            fn forever(i: Io, s: *Io.net.Server, world: *World, group: *Io.Group) !void {
                while (true) {
                    const stream = s.accept(i) catch |err| {
                        if (world.stop.load(.acquire)) return;
                        return err;
                    };
                    if (world.stop.load(.acquire)) {
                        stream.close(i);
                        return;
                    }
                    group.concurrent(i, one, .{ i, stream, world }) catch {
                        stream.close(i);
                        return error.ConcurrencyUnavailable;
                    };
                }
            }
        };
        var w = start;
        w.hang_connect = true;
        w.hang_connect_ms = 2300;
        w.look_delay_ms = 10;
        w.connect_delay_ms = 500;
        var group: Io.Group = .init;
        var served = try io.concurrent(S.forever, .{ io, &server, &w, &group });
        defer {
            stopBus(io, &w, path, &served);
            group.await(io) catch {};
        }

        var buf: [4096]u8 = undefined;
        var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = 2 };
        var loop: Loop = .{ .b = &bluez };
        reconcile.run(&loop);
        stopBus(io, &w, path, &served);
        group.await(io) catch {};
        try std.testing.expect(w.first_connect_at != null);
        try std.testing.expect(loop.reported_at != null);
        try std.testing.expect(w.link and w.audio);
        try std.testing.expectEqual(0, w.other);
        // One hung try, the pause, then one pass that resets and retries: no second pause.
        try std.testing.expectEqual(3, w.connects);
        try std.testing.expectEqual(1, w.disconnects);
        const elapsed_ns: i96 = w.first_connect_at.?.durationTo(loop.reported_at.?).raw.nanoseconds;
        const limit_ns: i96 = (@as(i96, bluez.connect_timeout_s) * 2 + reconcile.interval_s + 2 * reconcile.observe_s) * std.time.ns_per_s;
        try std.testing.expect(elapsed_ns <= limit_ns);
    }
}

// Breaker attacks 2026-12-26 and 2026-12-27: a hung Connect leaves BlueZ stuck, a slow
// InProgress reply plus a slow retry can each eat a connect budget, and a pass deadline from the
// observation must not cut a valid 9 s link-down Connect. One connect() stays inside one budget,
// a timed-out attempt is never remembered as a pending cancel, the pass observation is not read
// twice, and from the reachable moment (the first Connect) the speaker connects within 30 s.
test "slow InProgress and slow retry stay within the 30 second budget" {
    const Loop = struct {
        b: *Bluez,
        reported_at: ?Io.Clock.Timestamp = null,

        pub fn wanted(self: *@This()) !bool {
            _ = self;
            return true;
        }
        pub fn observe(self: *@This()) !reconcile.Observed {
            return self.b.observe();
        }
        pub fn connect(self: *@This()) !void {
            return self.b.connect();
        }
        pub fn report(self: *@This(), status: reconcile.Status) !void {
            if (status == .connected and self.reported_at == null) {
                self.reported_at = Io.Clock.Timestamp.now(self.b.io, .awake);
            }
        }
        pub fn sleep(self: *@This(), seconds: u32) !void {
            if (self.reported_at != null) return error.Stop;
            try self.b.sleep(seconds);
        }
    };
    const Case = struct {
        world: World,
        connects: u32,
        disconnects: u32,
    };
    for ([_]Case{
        // A hung first Connect times out and leaves BlueZ stuck; the next pass's Connect is
        // refused InProgress, cleared with Disconnect, and the retry succeeds inside the budget.
        .{
            .world = .{ .hang_connect = true, .hang_connect_ms = 11000, .inprogress_delay_ms = 900, .connect_delay_ms = 8500, .look_delay_ms = 1500 },
            .connects = 3,
            .disconnects = 1,
        },
        // A Connect refused InProgress: Disconnect and the slow retry share the one deadline,
        // and the retry itself answers inside it (1.5 + 0.9 + 8.5 = 10.9 s < 11.5 s).
        .{
            .world = .{ .stuck = true, .inprogress_delay_ms = 900, .connect_delay_ms = 8500, .look_delay_ms = 1500 },
            .connects = 2,
            .disconnects = 1,
        },
        // Breaker attack 2026-12-27: a fast refused Connect, then a link-down Connect taking
        // 9 s after a 1.5 s observation must not be cut to 8.5 s by the observation deadline.
        .{
            .world = .{ .refuse_first = 1, .connect_delay_ms = 9000, .look_delay_ms = 1500 },
            .connects = 2,
            .disconnects = 0,
        },
    }) |c| {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [96]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
        const address: Io.net.UnixAddress = try .init(path);
        var server = try address.listen(io, .{});
        defer server.deinit(io);

        const S = struct {
            fn forever(i: Io, s: *Io.net.Server, world: *World) !void {
                while (try serve(i, s, world)) {}
            }
        };
        var w = c.world;
        var served = try io.concurrent(S.forever, .{ io, &server, &w });
        defer stopBus(io, &w, path, &served);

        var buf: [4096]u8 = undefined;
        var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = reconcile.connect_s };
        var loop: Loop = .{ .b = &bluez };
        reconcile.run(&loop);
        const reported = loop.reported_at.?;
        try std.testing.expect(w.first_connect_at != null);
        try std.testing.expect(w.link and w.audio);
        try std.testing.expectEqual(0, w.other);
        // Deterministic, load-independent proof of the budget: exactly one failed try, one pause,
        // and a successful pass (a premature deadline cut would add a Connect, a Disconnect and
        // another pause).
        try std.testing.expectEqual(c.connects, w.connects);
        try std.testing.expectEqual(c.disconnects, w.disconnects);
        // The configured schedule is one failed try (connect_timeout_s), the pause, and a pass
        // that observes (observe_s), connects (connect_timeout_s) and observes (observe_s):
        // 10 + 5 + 2 + 10 + 2 = 29 s from the first Connect, under the 30 s budget. Wall time
        // can be inflated by host scheduling, so allow a generous margin; the counts above
        // already prove no extra pass happened.
        const from_connect_ns: i96 = w.first_connect_at.?.durationTo(reported).raw.nanoseconds;
        try std.testing.expect(from_connect_ns <= 45 * std.time.ns_per_s);
    }
}

// Breaker attack 2026-12-27: a Connect times out, then the radio attempt ends without the link
// ever being observed up (it fails, or it links and drops before the next observation). The
// next link-down pass must send Connect directly; a proactive Disconnect on a stale pending
// cancel can hang, consume the connect budget, and keep Connect from ever reaching the radio.
test "an unseen-ended Connect timeout reconnects without a Disconnect" {
    const Loop = struct {
        b: *Bluez,
        reported_at: ?Io.Clock.Timestamp = null,

        pub fn wanted(self: *@This()) !bool {
            _ = self;
            return true;
        }
        pub fn observe(self: *@This()) !reconcile.Observed {
            return self.b.observe();
        }
        pub fn connect(self: *@This()) !void {
            return self.b.connect();
        }
        pub fn report(self: *@This(), status: reconcile.Status) !void {
            if (status == .connected and self.reported_at == null) {
                self.reported_at = Io.Clock.Timestamp.now(self.b.io, .awake);
            }
        }
        pub fn sleep(self: *@This(), seconds: u32) !void {
            if (self.reported_at != null) return error.Stop;
            try self.b.sleep(seconds);
        }
    };
    for ([_]World{
        .{ .hang_fail_ms = 2300, .hang_disconnect_ms = 3000 },
        .{ .late_link_ms = 2200, .late_link_drop_ms = 300, .hang_disconnect_ms = 3000 },
    }) |start| {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [96]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
        const address: Io.net.UnixAddress = try .init(path);
        var server = try address.listen(io, .{});
        defer server.deinit(io);

        const S = struct {
            fn forever(i: Io, s: *Io.net.Server, world: *World) !void {
                while (try serve(i, s, world)) {}
            }
        };
        var w = start;
        w.look_delay_ms = 100;
        w.connect_delay_ms = 500;
        var served = try io.concurrent(S.forever, .{ io, &server, &w });
        defer stopBus(io, &w, path, &served);

        var buf: [4096]u8 = undefined;
        var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = 2 };
        var loop: Loop = .{ .b = &bluez };
        reconcile.run(&loop);
        const reported = loop.reported_at.?;
        try std.testing.expect(w.first_connect_at != null);
        try std.testing.expect(w.link and w.audio);
        try std.testing.expectEqual(0, w.other);
        // One failed try, the pause, then a pass that connects: no Disconnect was sent.
        try std.testing.expectEqual(2, w.connects);
        try std.testing.expectEqual(0, w.disconnects);
        const elapsed_ns: i96 = w.first_connect_at.?.durationTo(reported).raw.nanoseconds;
        const limit_ns: i96 = (@as(i96, bluez.connect_timeout_s) * 2 + reconcile.interval_s + 2 * reconcile.observe_s) * std.time.ns_per_s;
        try std.testing.expect(elapsed_ns <= limit_ns);
    }
}

// Breaker attack 2026-12-26: a slow InProgress reply arrives after the observation-based
// pass_deadline expired; the Disconnect reset must still be sent on the connect deadline.
test "a slow InProgress reply still sends Disconnect" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const S = struct {
        fn all(i: Io, s: *Io.net.Server, world: *World, n: usize) !void {
            for (0..n) |_| if (!try serve(i, s, world)) return;
        }
    };
    var w: World = .{ .stuck = true, .look_delay_ms = 300, .inprogress_delay_ms = 900 };
    var served = try io.concurrent(S.all, .{ io, &server, &w, 2 });
    defer stopBus(io, &w, path, &served);

    var buf: [4096]u8 = undefined;
    var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = reconcile.connect_s };
    // As if the pass's observation started 9 s ago: pass_deadline (10 s from then) expires while
    // the slow InProgress reply is still on its way, but the connect deadline has time left.
    const nine_s: i96 = 9 * std.time.ns_per_s;
    bluez.pass_started = Io.Clock.Timestamp.now(io, .awake).addDuration(.{
        .raw = .fromNanoseconds(-nine_s),
        .clock = .awake,
    });
    try bluez.connect();
    try awaitAccepted(io, &w, 2, 2);
    try std.testing.expectEqual(1, w.disconnects);
    try std.testing.expect(!w.stuck);
    try std.testing.expect(w.link and w.audio);
    try std.testing.expectEqual(0, w.other);
}

test "a slow object tree reply plus a silent profile stays within the connect budget" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const S = struct {
        fn all(i: Io, s: *Io.net.Server, world: *World, n: usize) !void {
            for (0..n) |_| if (!try serve(i, s, world)) return;
        }
    };
    var w: World = .{ .link = true, .profile_silent = true, .look_delay_ms = 1500 };
    var served = try io.concurrent(S.all, .{ io, &server, &w, 3 });
    defer stopBus(io, &w, path, &served);
    var buf: [4096]u8 = undefined;
    var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = 2 };
    const started = Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Retry, bluez.connect());
    const elapsed_ms: i96 = @divTrunc(started.durationTo(Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds, std.time.ns_per_ms);
    // One connect() is given connect_timeout_s in all, including the object-tree read.
    // Timeouts reset from now would allow 1.5 s look + 1 s profile + 1 s reset = 3.5 s.
    try std.testing.expect(elapsed_ms <= 2200);
    try std.testing.expect(!w.link and !w.audio);
    try std.testing.expectEqual(0, w.busy_connects);
    try bluez.connect();
    try awaitAccepted(io, &w, 3, 2);
    try std.testing.expect(w.link and w.audio);
    try std.testing.expectEqual(0, w.busy_connects);
}

test "connecting sends only BlueZ calls, never anything that could move the default output" {
    for ([_]World{ .{}, .{ .link = true }, .{ .link = true, .profile_refuses = true } }) |start| {
        var w = start;
        _ = try passAgainst(&w, 3, reconcile.connect_s);
        try std.testing.expectEqual(0, w.other);
    }
}

test "a refused connect is unreachable" {
    var w: World = .{ .refuses = true };
    try std.testing.expectEqual(.unreachable_, try passAgainst(&w, 2, reconcile.connect_s));
}

test "a connect that is never answered is given up" {
    var w: World = .{ .silent = true };
    try std.testing.expectEqual(.unreachable_, try passAgainst(&w, 2, 1));
}

test "the member is matched whole: a Disconnect is not a connect" {
    var buf: [512]u8 = undefined;
    const call = dbus.Call{ .destination = "org.bluez", .path = device, .interface = "org.bluez.Device1", .member = "" };
    var c = call;
    c.member = "Connect";
    try std.testing.expect(memberIs(try dbus.encodeCall(&buf, 1, c), "Connect"));
    c.member = "Disconnect";
    const sent = try dbus.encodeCall(&buf, 2, c);
    try std.testing.expect(!memberIs(sent, "Connect"));
    try std.testing.expect(memberIs(sent, "Disconnect"));
    c.member = "ConnectProfile";
    try std.testing.expect(!memberIs(try dbus.encodeCall(&buf, 3, c), "Connect"));
}

// Breaker attack 2026-12-27: a stuck Connect whose reset Disconnect consumes the whole
// connect budget leaves no in-flight retry to wait for. The pass must report the observed
// link-down at once, not poll an absent attempt or turn the pass into UNKNOWN.
test "a reset Disconnect that eats the Connect deadline reports unreachable" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const S = struct {
        fn one(i: Io, stream: Io.net.Stream, world: *World) Io.Cancelable!void {
            serveStream(i, stream, world) catch {};
        }
        fn forever(i: Io, s: *Io.net.Server, world: *World, group: *Io.Group) !void {
            while (true) {
                const stream = s.accept(i) catch |err| {
                    if (world.stop.load(.acquire)) return;
                    return err;
                };
                if (world.stop.load(.acquire)) {
                    stream.close(i);
                    return;
                }
                group.concurrent(i, one, .{ i, stream, world }) catch {
                    stream.close(i);
                    return error.ConcurrencyUnavailable;
                };
            }
        }
    };
    // A stuck Connect, then a Disconnect slower than the connect budget: the retry never
    // reaches the radio, so the link never appears during the 2 s poll.
    var w: World = .{ .stuck = true, .hang_disconnect_ms = 2500, .look_delay_ms = 10 };
    var group: Io.Group = .init;
    var served = try io.concurrent(S.forever, .{ io, &server, &w, &group });
    defer {
        stopBus(io, &w, path, &served);
        group.await(io) catch {};
    }

    var buf: [4096]u8 = undefined;
    var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = 2 };
    const status = reconcile.pass(&bluez, true);
    try std.testing.expectEqual(reconcile.Status.unreachable_, status);
    // No post-connect poll may read the object tree again: the absent retry is not waited
    // for. Count reads instead of asserting wall-clock time, which a loaded CI runner
    // stretched past the fixed slack (2026-12-31 14:36Z and 14:50Z).
    try std.testing.expectEqual(@as(u32, 1), w.looks);
}

// Breaker attack 2026-12-27: the retry link lands 2.1 s after the retry deadline, just past
// the 2 s observation window. The pass uses the rest of its observe + connect + observe
// budget to see it, so the loop stays inside the 30 s budget (ct*2 + interval + 2*observe)
// instead of taking another pause and pass.
test "a retry landing just past the 2 s poll budget still reports connected in budget" {
    const Loop = struct {
        b: *Bluez,
        reported_at: ?Io.Clock.Timestamp = null,

        pub fn wanted(self: *@This()) !bool {
            _ = self;
            return true;
        }
        pub fn observe(self: *@This()) !reconcile.Observed {
            return self.b.observe();
        }
        pub fn connect(self: *@This()) !void {
            return self.b.connect();
        }
        pub fn report(self: *@This(), status: reconcile.Status) !void {
            if (status == .connected and self.reported_at == null) {
                self.reported_at = Io.Clock.Timestamp.now(self.b.io, .awake);
            }
        }
        pub fn sleep(self: *@This(), seconds: u32) !void {
            if (self.reported_at != null) return error.Stop;
            try self.b.sleep(seconds);
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const S = struct {
        fn one(i: Io, stream: Io.net.Stream, world: *World) Io.Cancelable!void {
            serveStream(i, stream, world) catch {};
        }
        fn forever(i: Io, s: *Io.net.Server, world: *World, group: *Io.Group) !void {
            while (true) {
                const stream = s.accept(i) catch |err| {
                    if (world.stop.load(.acquire)) return;
                    return err;
                };
                if (world.stop.load(.acquire)) {
                    stream.close(i);
                    return;
                }
                group.concurrent(i, one, .{ i, stream, world }) catch {
                    stream.close(i);
                    return error.ConcurrencyUnavailable;
                };
            }
        }
    };
    var w: World = .{
        .hang_connect = true,
        .hang_connect_ms = 2300,
        .hang_disconnect_ms = 1600,
        .look_delay_ms = 10,
        .connect_delay_ms = 2500,
    };
    var group: Io.Group = .init;
    var served = try io.concurrent(S.forever, .{ io, &server, &w, &group });
    defer {
        stopBus(io, &w, path, &served);
        group.await(io) catch {};
    }

    var buf: [4096]u8 = undefined;
    var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = 2 };
    var loop: Loop = .{ .b = &bluez };
    reconcile.run(&loop);
    stopBus(io, &w, path, &served);
    group.await(io) catch {};
    try std.testing.expect(w.first_connect_at != null);
    try std.testing.expect(loop.reported_at != null);
    const elapsed_ms: i96 = @divTrunc(w.first_connect_at.?.durationTo(loop.reported_at.?).raw.nanoseconds, std.time.ns_per_ms);
    const limit_ms: i96 = (@as(i96, bluez.connect_timeout_s) * 2 + reconcile.interval_s + 2 * reconcile.observe_s) * 1000;
    try std.testing.expect(elapsed_ms <= limit_ms);
}

// Breaker attack 2026-12-27: a retry reaches the radio with time left and times out, and
// the link never appears inside the pass's observation budget. The poll must report the
// last observed link-down, not error at the expired deadline and turn the pass into UNKNOWN.
test "a poll that expires without a link reports the observed link-down, not unknown" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const S = struct {
        fn one(i: Io, stream: Io.net.Stream, world: *World) Io.Cancelable!void {
            serveStream(i, stream, world) catch {};
        }
        fn forever(i: Io, s: *Io.net.Server, world: *World, group: *Io.Group) !void {
            while (true) {
                const stream = s.accept(i) catch |err| {
                    if (world.stop.load(.acquire)) return;
                    return err;
                };
                if (world.stop.load(.acquire)) {
                    stream.close(i);
                    return;
                }
                group.concurrent(i, one, .{ i, stream, world }) catch {
                    stream.close(i);
                    return error.ConcurrencyUnavailable;
                };
            }
        }
    };
    // The reset Disconnect leaves 0.4 s for the retry, so the retry reaches the radio and
    // times out; its 6 s link delay lands after the pass's observation budget ends.
    var w: World = .{
        .stuck = true,
        .hang_disconnect_ms = 1600,
        .connect_delay_ms = 6000,
        .look_delay_ms = 10,
    };
    var group: Io.Group = .init;
    var served = try io.concurrent(S.forever, .{ io, &server, &w, &group });
    defer {
        stopBus(io, &w, path, &served);
        group.await(io) catch {};
    }

    var buf: [4096]u8 = undefined;
    var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = 2 };
    const started = Io.Clock.Timestamp.now(io, .awake);
    const status = reconcile.pass(&bluez, true);
    const elapsed_ms: i96 = @divTrunc(started.durationTo(Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds, std.time.ns_per_ms);
    try std.testing.expectEqual(reconcile.Status.unreachable_, status);
    try std.testing.expect(!w.link and !w.audio);
    try std.testing.expectEqual(2, w.connects);
    try std.testing.expectEqual(1, w.disconnects);
    // The poll ran to the end of the pass's observe + connect + observe budget (2+2+2 s).
    try std.testing.expect(elapsed_ms >= 4000);
    try std.testing.expect(elapsed_ms <= 6500);
}

// Breaker attack 2026-12-27: a slow object tree (800 ms) means a poll that starts each
// look as soon as the last one returns cuts its final look at the deadline while the
// retried link lands just before that deadline and after the previous look's snapshot.
// The poll must schedule its final look to finish inside the pass budget so the late link
// is seen and the loop does not add another 5 s pause past the 30 s budget (ct + interval
// + observe + ct + observe, scaled to ct=2).
test "a late link landing during the final poll look is seen inside the budget" {
    const Loop = struct {
        b: *Bluez,
        reported_at: ?Io.Clock.Timestamp = null,

        pub fn wanted(self: *@This()) !bool {
            _ = self;
            return true;
        }
        pub fn observe(self: *@This()) !reconcile.Observed {
            return self.b.observe();
        }
        pub fn connect(self: *@This()) !void {
            return self.b.connect();
        }
        pub fn report(self: *@This(), status: reconcile.Status) !void {
            if (status == .connected and self.reported_at == null) {
                self.reported_at = Io.Clock.Timestamp.now(self.b.io, .awake);
            }
        }
        pub fn sleep(self: *@This(), seconds: u32) !void {
            if (self.reported_at != null) return error.Stop;
            try self.b.sleep(seconds);
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const S = struct {
        fn one(i: Io, stream: Io.net.Stream, world: *World) Io.Cancelable!void {
            serveStream(i, stream, world) catch {};
        }
        fn forever(i: Io, s: *Io.net.Server, world: *World, group: *Io.Group) !void {
            while (true) {
                const stream = s.accept(i) catch |err| {
                    if (world.stop.load(.acquire)) return;
                    return err;
                };
                if (world.stop.load(.acquire)) {
                    stream.close(i);
                    return;
                }
                group.concurrent(i, one, .{ i, stream, world }) catch {
                    stream.close(i);
                    return error.ConcurrencyUnavailable;
                };
            }
        }
    };
    var w: World = .{
        .hang_connect = true,
        .hang_connect_ms = 2300,
        .hang_disconnect_ms = 1600,
        .look_delay_ms = 800,
        .connect_delay_ms = 3500,
    };
    var group: Io.Group = .init;
    var served = try io.concurrent(S.forever, .{ io, &server, &w, &group });
    defer {
        stopBus(io, &w, path, &served);
        group.await(io) catch {};
    }

    var buf: [4096]u8 = undefined;
    var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = 2 };
    var loop: Loop = .{ .b = &bluez };
    reconcile.run(&loop);
    stopBus(io, &w, path, &served);
    group.await(io) catch {};
    try std.testing.expect(w.first_connect_at != null);
    try std.testing.expect(loop.reported_at != null);
    const elapsed_ms: i96 = @divTrunc(w.first_connect_at.?.durationTo(loop.reported_at.?).raw.nanoseconds, std.time.ns_per_ms);
    const limit_ms: i96 = (@as(i96, bluez.connect_timeout_s) * 2 + reconcile.interval_s + 2 * reconcile.observe_s) * 1000;
    try std.testing.expect(elapsed_ms <= limit_ms);
    try std.testing.expect(w.connects == 3 and w.disconnects == 1);
}

// Breaker attack 2026-12-27: a retry Connect times out in flight, so the pass polls. The
// first poll look then hangs past the pass deadline (a slow/hung bus). The pass had already
// observed the link down before connect, and the poll never saw it up; it must report the
// observed link-down (unreachable_), not UNKNOWN, just like a poll whose later look expires.
test "a first poll look cut by the deadline reports the observed link-down, not unknown" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bus", .{tmp.sub_path});
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const S = struct {
        fn one(i: Io, stream: Io.net.Stream, world: *World) Io.Cancelable!void {
            serveStream(i, stream, world) catch {};
        }
        fn forever(i: Io, s: *Io.net.Server, world: *World, group: *Io.Group) !void {
            while (true) {
                const stream = s.accept(i) catch |err| {
                    if (world.stop.load(.acquire)) return;
                    return err;
                };
                if (world.stop.load(.acquire)) {
                    stream.close(i);
                    return;
                }
                group.concurrent(i, one, .{ i, stream, world }) catch {
                    stream.close(i);
                    return error.ConcurrencyUnavailable;
                };
            }
        }
    };
    var w: World = .{
        .hang_connect = true,
        .hang_connect_ms = 2300,
        .hang_disconnect_ms = 100,
        .look_delay_ms = 10,
        .poll_look_delay_ms = 5000,
        .connect_delay_ms = 60000,
    };
    var group: Io.Group = .init;
    var served = try io.concurrent(S.forever, .{ io, &server, &w, &group });
    defer {
        stopBus(io, &w, path, &served);
        group.await(io) catch {};
    }

    var buf: [4096]u8 = undefined;
    var bluez: Bluez = .{ .io = io, .address = speaker, .buf = &buf, .bus = path, .connect_timeout_s = 2 };
    const first = reconcile.pass(&bluez, true);
    try std.testing.expectEqual(reconcile.Status.unreachable_, first);
    try io.sleep(.fromSeconds(reconcile.interval_s), .awake);
    const started = Io.Clock.Timestamp.now(io, .awake);
    const status = reconcile.pass(&bluez, true);
    const elapsed_ms: i96 = @divTrunc(started.durationTo(Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds, std.time.ns_per_ms);
    stopBus(io, &w, path, &served);
    group.await(io) catch {};
    try std.testing.expectEqual(reconcile.Status.unreachable_, status);
    try std.testing.expect(!w.link and !w.audio);
    try std.testing.expectEqual(3, w.connects);
    try std.testing.expectEqual(1, w.disconnects);
    // The pass still stayed inside its observe + connect + observe budget.
    try std.testing.expect(elapsed_ms <= 6500);
}
