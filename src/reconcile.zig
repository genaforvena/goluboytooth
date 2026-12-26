//! Compare what is wanted with what BlueZ says now, and fix the difference.
//!
//! The loop keeps no memory: every pass starts from a fresh observation, so killing it at any point
//! loses nothing. The world is passed in as a value with `observe() !Observed`, `connect() !void`,
//! and for `run` also `wanted() !bool`, `report(Status) void` and `sleep(seconds) !void`, so tests
//! run against a fake one with its own clock.
//!
//! A bonded Bluetooth speaker does not announce that it is in range; the only way to find out is to
//! try to connect. So "reachable means connected within 30 seconds" is met by trying often enough.
const std = @import("std");

/// The longest one observation and one connect may take; BlueZ is given up on after that.
pub const observe_s = 2;
pub const connect_s = 10;
/// Pause between passes.
pub const interval_s = 5;

// The worst case: a failed try finishes in one connect budget (a stale-link teardown shares it
// with the pass's observation, a connect that fails for reachability is given the same 10 s),
// then come the pause and a pass that observes, connects and observes again.
comptime {
    std.debug.assert(connect_s + interval_s + observe_s + connect_s + observe_s <= 30);
}

/// The longest a pass may spend observing and then tearing down a stale link; the teardown
/// deadline starts with the observation, not with the connect call.
pub const teardown_s = connect_s;

pub const Observed = struct {
    powered: bool,
    bonded: bool,
    connected: bool,
};

pub const Status = enum {
    /// Not wanted: the link is left as it is.
    idle,
    connected,
    /// Wanted, bonded and not connected: a connect was tried and did not (yet) succeed.
    unreachable_,
    adapter_off,
    /// Only a person can pair; the loop never tries.
    not_bonded,
    /// BlueZ could not be asked, so nothing is claimed about the link.
    unknown,
};

/// One pass. `connected` is returned only when an observation said so, never because a connect call
/// returned success.
pub fn pass(bluez: anytype, wanted: bool) Status {
    const seen: Observed = bluez.observe() catch return .unknown;
    if (!wanted) return .idle;
    if (!seen.powered) return .adapter_off;
    if (!seen.bonded) return .not_bonded;
    if (seen.connected) return .connected;
    bluez.connect() catch return .unreachable_;
    const after: Observed = bluez.observe() catch return .unknown;
    return if (after.connected) .connected else .unreachable_;
}

/// One pass of the loop: an unreadable wish is reported as UNKNOWN, and nothing is touched.
fn step(bluez: anytype) !void {
    const status = if (bluez.wanted()) |w| pass(bluez, w) else |_| .unknown;
    try bluez.report(status);
}

/// One pass for `--once`: an unreadable wish is an error, and nothing is reported.
pub fn once(bluez: anytype) !void {
    const wanted = try bluez.wanted();
    try bluez.report(pass(bluez, wanted));
}

/// Passes until `sleep` fails, which is how a caller stops the loop. Nothing is cleaned up on the
/// way out.
pub fn run(bluez: anytype) void {
    while (true) {
        step(bluez) catch {};
        bluez.sleep(interval_s) catch return;
    }
}

const Fake = struct {
    now: u32 = 0,
    /// The speaker answers from this second on.
    reachable_at: u32 = 0,
    /// When the loop first said "connected".
    reported_at: ?u32 = null,
    powered: bool = true,
    bonded: bool = true,
    broken: bool = false,
    lies: bool = false,
    connected_at: ?u32 = null,
    connects: u32 = 0,
    stop_at: u32 = 200,
    unreadable: bool = false,
    /// BlueZ answers at once, so only the pause holds the loop back.
    instant: bool = false,
    reports: u32 = 0,
    last: ?Status = null,
    /// Kill the loop just before its step number `kill_at` (observe, connect and sleep all count).
    kill_at: ?u32 = null,
    steps: u32 = 0,
    dead: bool = false,

    /// Counts one step of the loop. Once it is killed, the loop does nothing and the world is kept.
    fn alive(f: *Fake) bool {
        if (f.dead) return false;
        if (f.kill_at) |k| {
            if (f.steps == k) {
                f.dead = true;
                return false;
            }
        }
        f.steps += 1;
        return true;
    }

    fn wanted(f: *Fake) !bool {
        if (f.unreadable) return error.NoFile;
        return true;
    }

    fn report(f: *Fake, status: Status) !void {
        f.reports += 1;
        f.last = status;
        if (status == .connected and f.reported_at == null) f.reported_at = f.now;
    }

    /// Observations and connects are as slow as they are allowed to be.
    fn observe(f: *Fake) !Observed {
        if (!f.alive()) return error.Killed;
        if (!f.instant) f.now += observe_s;
        if (f.broken) return error.NoBlueZ;
        // As BlueZ does: switching the radio off drops the link. The observation is taken first,
        // so a powered-off radio never reports a link, and the link is gone for the next power-on.
        const connected = f.powered and f.connected_at != null;
        if (!f.powered) f.connected_at = null;
        return .{ .powered = f.powered, .bonded = f.bonded, .connected = connected };
    }

    fn connect(f: *Fake) !void {
        if (!f.alive()) return error.Killed;
        f.connects += 1;
        const started = f.now;
        if (!f.instant) f.now += connect_s;
        if (f.lies) return;
        if (started < f.reachable_at) return error.PageTimeout;
        f.connected_at = f.now;
    }

    fn sleep(f: *Fake, seconds: u32) !void {
        if (!f.alive()) return error.Stop;
        f.now += seconds;
        if (f.now >= f.stop_at) return error.Stop;
    }
};

test "a reachable speaker is connected within 30 seconds, whenever it appears" {
    for (0..100) |at| {
        var f: Fake = .{ .reachable_at = @intCast(at) };
        run(&f);
        try std.testing.expect(f.reported_at.? - f.reachable_at <= 30);
    }
}

test "a dropped link is brought back within 30 seconds by a loop started from nothing" {
    var f: Fake = .{};
    run(&f);
    f.connected_at = null;
    f.reported_at = null;
    const dropped = f.now;
    f.stop_at = dropped + 60;
    run(&f);
    try std.testing.expect(f.reported_at.? - dropped <= 30);
}

test "kill at any step, then a fresh loop from the same world converges within 30 seconds" {
    // The world is what survives a kill: the speaker, its link and the clock. The loop's own state
    // is dropped, as a restart by the service does.
    for ([_]u32{ 0, 20 }) |reach| {
        for (0..40) |kill| {
            var f: Fake = .{ .reachable_at = reach, .kill_at = @intCast(kill) };
            run(&f);
            try std.testing.expect(f.dead);
            var g = f;
            g.dead = false;
            g.kill_at = null;
            g.steps = 0;
            g.reported_at = null;
            const restart = g.now;
            g.stop_at = restart + 60;
            run(&g);
            // The speaker is reachable from the later of its arrival and the restart.
            const from = @max(reach, restart);
            try std.testing.expect(g.reported_at != null);
            try std.testing.expect(g.reported_at.? - from <= 30);
        }
    }
}

test "radio off then on: connected again within 60 seconds, with nobody touching it" {
    var f: Fake = .{};
    run(&f);
    try std.testing.expect(f.connected_at != null);
    // Powering the radio off takes the link down with it, and nothing is seen as connected meanwhile.
    f.powered = false;
    const seen = try f.observe();
    try std.testing.expect(!seen.connected);
    try std.testing.expect(f.connected_at == null);
    f.stop_at = f.now + 30;
    run(&f);
    try std.testing.expectEqual(Status.adapter_off, f.last.?);
    // Power on: the loop must make the link again, not find the old one.
    f.powered = true;
    f.reported_at = null;
    const connects_before = f.connects;
    const on = f.now;
    f.stop_at = on + 60;
    run(&f);
    try std.testing.expect(f.connects > connects_before);
    try std.testing.expect(f.reported_at.? - on <= 60);
}

test "one pass reports once without sleeping" {
    var f: Fake = .{ .instant = true, .connected_at = 0 };
    try once(&f);
    try std.testing.expectEqual(1, f.reports);
    try std.testing.expectEqual(Status.connected, f.last.?);
    try std.testing.expectEqual(0, f.now);
    try std.testing.expectEqual(0, f.connects);
    var unreadable: Fake = .{ .unreadable = true };
    try std.testing.expectError(error.NoFile, once(&unreadable));
    try std.testing.expectEqual(0, unreadable.reports);
    try std.testing.expectEqual(0, unreadable.connects);
}

test "one pass returns a failed report" {
    const Failing = struct {
        fn wanted(_: *@This()) !bool {
            return true;
        }
        fn observe(_: *@This()) !Observed {
            return error.NoBlueZ;
        }
        fn connect(_: *@This()) !void {
            return error.NoBlueZ;
        }
        fn report(_: *@This(), _: Status) !void {
            return error.StatusFileWriteFailed;
        }
    };
    var f: Failing = .{};
    try std.testing.expectError(error.StatusFileWriteFailed, once(&f));
}

test "a connected speaker is left alone" {
    var f: Fake = .{ .connected_at = 0 };
    run(&f);
    try std.testing.expectEqual(0, f.connects);
}

test "nothing is connected when it is not wanted, not bonded or the radio is off" {
    var unwanted: Fake = .{};
    var unbonded: Fake = .{ .bonded = false };
    var off: Fake = .{ .powered = false };
    try std.testing.expectEqual(.idle, pass(&unwanted, false));
    try std.testing.expectEqual(.not_bonded, pass(&unbonded, true));
    try std.testing.expectEqual(.adapter_off, pass(&off, true));
    try std.testing.expectEqual(0, unwanted.connects + unbonded.connects + off.connects);
}

test "with the wish unreadable nothing is touched" {
    var f: Fake = .{ .unreadable = true };
    run(&f);
    try std.testing.expectEqual(0, f.connects);
    try std.testing.expect(f.reports > 0);
    try std.testing.expectEqual(Status.unknown, f.last.?);
}

test "connected is only claimed from an observation" {
    var liar: Fake = .{ .lies = true };
    try std.testing.expectEqual(.unreachable_, pass(&liar, true));
    var gone: Fake = .{ .broken = true };
    try std.testing.expectEqual(.unknown, pass(&gone, true));
}

test "a stale link torn down at the full budget still connects a reachable speaker within 30 seconds" {
    // Worst case: the speaker is already reachable when the pass starts, but BlueZ still
    // reports a stale link whose audio profile refuses. The observation and teardown share the
    // connect budget from the observation's start (reconcile.teardown_s), so the teardown pass
    // finishes 10 s after it started; then come the pause and a fresh pass that observes,
    // connects and observes. The report lands 29 s after the speaker became reachable.
    const Stale = struct {
        now: u32 = 0,
        stale: bool = true,
        connected: bool = false,
        reachable_at: u32 = 0,
        reported_at: ?u32 = null,
        stop_at: u32 = 200,

        fn wanted(_: *@This()) !bool {
            return true;
        }
        fn report(f: *@This(), status: Status) !void {
            if (status == .connected and f.reported_at == null) f.reported_at = f.now;
        }
        fn observe(f: *@This()) !Observed {
            f.now += observe_s;
            return .{ .powered = true, .bonded = true, .connected = f.connected };
        }
        fn connect(f: *@This()) !void {
            const started = f.now;
            if (f.stale) {
                // The teardown deadline starts with the pass's observation, while the
                // observation has already spent observe_s of the teardown budget.
                f.now += teardown_s - observe_s;
                f.stale = false;
                return error.Retry;
            }
            f.now += connect_s;
            if (started < f.reachable_at) return error.PageTimeout;
            f.connected = true;
        }
        fn sleep(f: *@This(), seconds: u32) !void {
            f.now += seconds;
            if (f.now >= f.stop_at) return error.Stop;
        }
    };
    for (0..100) |at| {
        var f: Stale = .{ .reachable_at = @intCast(at) };
        run(&f);
        try std.testing.expect(f.reported_at != null);
        try std.testing.expect(f.reported_at.? - f.reachable_at <= 30);
    }
    var worst: Stale = .{};
    run(&worst);
    try std.testing.expectEqual(teardown_s + interval_s + observe_s + connect_s + observe_s, worst.reported_at.?);
    try std.testing.expectEqual(29, worst.reported_at.? - worst.reachable_at);
}

test "a speaker that never answers is tried at most once per pause, and never called connected" {
    const hour = 3600;
    // Failing at once or only at the deadline, and a connect that claims success.
    for ([_]Fake{ .{ .instant = true }, .{}, .{ .instant = true, .lies = true } }) |start| {
        var f = start;
        f.reachable_at = std.math.maxInt(u32);
        f.stop_at = hour;
        run(&f);
        const try_s: u32 = if (f.instant) 0 else observe_s + connect_s;
        try std.testing.expect(f.connects > 0);
        try std.testing.expect(f.connects <= hour / (interval_s + try_s) + 1);
        try std.testing.expectEqual(null, f.reported_at);
        try std.testing.expectEqual(Status.unreachable_, f.last.?);
    }
    var gone: Fake = .{ .instant = true, .broken = true, .stop_at = hour };
    run(&gone);
    try std.testing.expect(gone.reports <= hour / interval_s + 1);
    try std.testing.expectEqual(0, gone.connects);
    try std.testing.expectEqual(Status.unknown, gone.last.?);
}
