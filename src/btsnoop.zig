//! List connects and disconnects in a btsnoop capture: `zig build btsnoop -- FILE...`
//! for the raw events, `zig build drops -- FILE...` for each link paired with its end,
//! how long it lived and the gap after it (the report row 1.2 needs).
//!
//! A btsnoop file has no end marker and no record count, so a file cut between two records cannot
//! be told from a whole one. The output therefore only speaks for the span of the records read,
//! and says UNKNOWN about everything after it. Exit 0: every byte decoded, nothing damaged (not
//! "complete"). Exit 3: UNKNOWN (truncated, unknown format, lost or no packets, unreadable).
//! Device addresses and keys are never printed.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const magic = "btsnoop\x00";
const h4 = 1002;
const monitor = 2001;
const epoch_us: i64 = 0x00DC_DDB3_0F2F_8000; // btsnoop timestamp of 1970-01-01
const last_us: i64 = 253_402_300_800 * 1_000_000 - 1; // end of year 9999
/// Recorder timestamp acquisition jitter under load can put a non-link record (ACL data, a
/// benign HCI event such as Number Of Completed Packets) milliseconds before the previous
/// record. The live 2026-12-17 capture with an active audio stream showed benign reversals up
/// to 1.319 ms. Only reversals under 50 ms of records that cannot change link state are
/// tolerated; any reversal of a link event, and any larger reversal, stays UNKNOWN.
const jitter_us: i64 = 50_000;

const Kind = enum { connect, connect_failed, disconnect, controller_closed };

pub const Event = struct {
    /// Unix microseconds, UTC; null when the record's timestamp is nonsense.
    time_us: ?i64,
    kind: Kind,
    handle: u16,
    /// HCI error code; null where the controller gave none.
    reason: ?u8 = null,
    adapter: u16 = 0,
};

pub const Problem = enum {
    not_btsnoop,
    unknown_format,
    truncated_header,
    truncated_record,
    recorder_dropped,
    event_cut_short,
    short_event,
    bad_timestamp,
    time_reversed,
    no_packets,

    fn text(p: Problem) []const u8 {
        return switch (p) {
            .not_btsnoop => "not a btsnoop file",
            .unknown_format => "unknown btsnoop version or datalink",
            .truncated_header => "truncated record header",
            .truncated_record => "truncated record",
            .recorder_dropped => "the recorder dropped packets",
            .event_cut_short => "event cut short by the recorder",
            .short_event => "short HCI event",
            .bad_timestamp => "bad timestamp",
            .time_reversed => "record timestamps go backwards",
            .no_packets => "no HCI packets",
        };
    }
};

pub const Close = struct { adapter: u16, time_us: ?i64, at: usize };

pub const Result = struct {
    events: []const Event,
    problems: std.EnumSet(Problem),
    /// Times of the earliest and latest whole record with a readable timestamp.
    first_us: ?i64 = null,
    final_us: ?i64 = null,
    /// Earliest link event timestamp (a record that can change link state).
    /// The cross-file boundary check needs it: a sub-ms reversal is tolerated
    /// across files only when no link event in the later file predates the
    /// earlier file's latest record.
    earliest_link_us: ?i64 = null,
    /// Controller closes (opcode 1/9) seen, in order. decode synthesizes a
    /// controller-closed event only for links it opened itself, so a close that
    /// kills a link opened in an earlier file is carried here for the combined
    /// report to pair up.
    closes: []const Close = &.{},
};

fn reasonName(code: u8) []const u8 {
    return switch (code) {
        0x04 => "page timeout",
        0x05 => "authentication failure",
        0x08 => "connection timeout (link lost)",
        0x0B => "connection already exists",
        0x10 => "connection accept timeout",
        0x13 => "remote user terminated",
        0x14 => "remote low resources",
        0x15 => "remote powering off",
        0x16 => "terminated by local host",
        0x22 => "LL response timeout",
        0x3E => "failed to be established",
        else => "unnamed code",
    };
}

const Found = struct { kind: Kind, handle: u16, reason: ?u8 = null };

/// A connection event in an HCI event packet, or null for any other event.
fn parseEvent(body: []const u8) error{Short}!?Found {
    if (body.len < 2 or body.len < 2 + @as(usize, body[1])) return error.Short;
    var code = body[0];
    var params = body[2..][0..body[1]];
    // LE connection complete and enhanced connection complete.
    if (code == 0x3E and params.len > 0 and (params[0] == 0x01 or params[0] == 0x0A)) {
        code = 0x03;
        params = params[1..];
    }
    if (code != 0x03 and code != 0x05 and code != 0x2C) return null;
    if (params.len < @as(usize, if (code == 0x05) 4 else 3)) return error.Short;
    const status = params[0];
    const handle = std.mem.readInt(u16, params[1..3], .little) & 0x0FFF;
    if (code == 0x05) {
        return if (status == 0) .{ .kind = .disconnect, .handle = handle, .reason = params[3] } else null;
    }
    if (status == 0) return .{ .kind = .connect, .handle = handle };
    return .{ .kind = .connect_failed, .handle = handle, .reason = status };
}

/// Everything allocated comes from `arena`.
pub fn decode(arena: Allocator, data: []const u8) Allocator.Error!Result {
    var problems: std.EnumSet(Problem) = .empty;
    if (data.len < 16 or !std.mem.startsWith(u8, data, magic)) {
        problems.insert(.not_btsnoop);
        return .{ .events = &.{}, .problems = problems };
    }
    const version = std.mem.readInt(u32, data[8..12], .big);
    const datalink = std.mem.readInt(u32, data[12..16], .big);
    if (version != 1 or (datalink != h4 and datalink != monitor)) {
        problems.insert(.unknown_format);
        return .{ .events = &.{}, .problems = problems };
    }

    var events: std.ArrayList(Event) = .empty;
    var open: std.ArrayList(struct { adapter: u16, handle: u16 }) = .empty;
    var closes: std.ArrayList(Close) = .empty;
    var result: Result = .{ .events = &.{}, .problems = problems };
    var rest = data[16..];
    var packets: usize = 0;
    while (rest.len > 0) {
        if (rest.len < 24) {
            result.problems.insert(.truncated_header);
            break;
        }
        const original = std.mem.readInt(u32, rest[0..4], .big);
        const length = std.mem.readInt(u32, rest[4..8], .big);
        const flags = std.mem.readInt(u32, rest[8..12], .big);
        const drops = std.mem.readInt(u32, rest[12..16], .big);
        const stamp = std.mem.readInt(i64, rest[16..24], .big);
        rest = rest[24..];
        if (length > rest.len) {
            result.problems.insert(.truncated_record);
            break;
        }
        const packet = rest[0..length];
        rest = rest[length..];

        var time_us: ?i64 = std.math.sub(i64, stamp, epoch_us) catch null;
        if (time_us) |t| if (t < 0 or t > last_us) {
            time_us = null;
        };
        if (time_us == null) result.problems.insert(.bad_timestamp);
        if (drops != 0) result.problems.insert(.recorder_dropped);

        var adapter: u16 = 0;
        var body: ?[]const u8 = null;
        var link_event = false;
        if (datalink == monitor) {
            adapter = @intCast(flags >> 16);
            const opcode: u16 = @truncate(flags);
            switch (opcode) {
                // Controller deleted or closed: its links die and no disconnect event is sent.
                1, 9 => {
                    link_event = true;
                    try closes.append(arena, .{ .adapter = adapter, .time_us = time_us, .at = events.items.len });
                    var i: usize = 0;
                    while (i < open.items.len) {
                        if (open.items[i].adapter != adapter) {
                            i += 1;
                            continue;
                        }
                        const gone = open.orderedRemove(i);
                        try events.append(arena, .{ .time_us = time_us, .kind = .controller_closed, .handle = gone.handle, .adapter = adapter });
                    }
                },
                2...7 => {
                    packets += 1;
                    if (opcode == 3) body = packet;
                },
                else => {},
            }
        } else {
            packets += 1;
            if (packet.len > 0 and packet[0] == 0x04) body = packet[1..];
        }
        var found: ?Found = null;
        if (body) |event_body| {
            if (original > length) result.problems.insert(.event_cut_short);
            found = parseEvent(event_body) catch blk: {
                result.problems.insert(.short_event);
                break :blk null;
            };
            if (found != null) link_event = true;
        }
        if (time_us) |t| {
            if (result.first_us) |f| result.first_us = @min(f, t) else result.first_us = t;
            if (link_event) {
                if (result.earliest_link_us) |e| result.earliest_link_us = @min(e, t) else result.earliest_link_us = t;
            }
            if (result.final_us) |p| {
                if (t < p and (link_event or p - t >= jitter_us)) result.problems.insert(.time_reversed);
                result.final_us = @max(p, t);
            } else result.final_us = t;
        }
        const f = found orelse continue;
        try events.append(arena, .{ .time_us = time_us, .kind = f.kind, .handle = f.handle, .reason = f.reason, .adapter = adapter });
        if (f.kind == .connect_failed) continue;
        for (open.items, 0..) |link, i| {
            if (link.adapter == adapter and link.handle == f.handle) {
                _ = open.orderedRemove(i);
                break;
            }
        }
        if (f.kind == .connect) try open.append(arena, .{ .adapter = adapter, .handle = f.handle });
    }
    if (packets == 0) result.problems.insert(.no_packets);
    result.events = events.items;
    result.closes = closes.items;
    return result;
}

fn writeTime(w: *Writer, time_us: ?i64) Writer.Error!void {
    const t: u64 = @intCast(time_us orelse return w.writeAll("time-unknown"));
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = t / 1_000_000 };
    const year_day = seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = seconds.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,         month_day.month.numeric(), @as(u32, month_day.day_index) + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(),  day.getSecondsIntoMinute(),
        t % 1_000_000 / 1000,
    });
}
/// How long a link lived: whole seconds, then minutes, hours, days as the span grows.
fn span(w: *Writer, a: ?i64, b: ?i64) Writer.Error!void {
    const x = a orelse return w.writeAll("unknown");
    const y = b orelse return w.writeAll("unknown");
    if (y < x) return w.writeAll("unknown");
    const secs: u64 = @intCast(@divTrunc(y - x, 1_000_000));
    if (secs < 60) return w.print("{d}s", .{secs});
    if (secs < 3600) return w.print("{d}m{d:0>2}s", .{ secs / 60, secs % 60 });
    if (secs < 86400) return w.print("{d}h{d:0>2}m", .{ secs / 3600, secs % 3600 / 60 });
    return w.print("{d}d{d:0>2}h", .{ secs / 86400, secs % 86400 / 3600 });
}

/// The report row 1.2 needs: each connect paired with its disconnect, how long the link
/// lived, why it ended, how long until the next link, and a tally of distinct reasons.
/// A link still open at the last record is "still up" to that record, never as ended.
/// up= and gap= for the link ending at events[index], paired on (adapter, handle) as decode
/// tracks open links. The backward search stops at another ending for that link, so a close
/// is never crossed: a disconnect after a controller close has no connect in view.
fn writePairing(w: *Writer, events: []const Event, index: usize, times_reliable: bool) Writer.Error!void {
    const e = events[index];
    var found_connect = false;
    var opened: ?i64 = null;
    var j = index;
    while (j > 0) {
        j -= 1;
        const p = events[j];
        if (p.adapter != e.adapter or p.handle != e.handle) continue;
        if (p.kind == .disconnect or p.kind == .controller_closed) break;
        if (p.kind == .connect) {
            found_connect = true;
            opened = p.time_us;
            break;
        }
    }
    if (!found_connect) {
        try w.writeAll(" up=unknown (its connect is not in these records)");
    } else {
        try w.writeAll(" up=");
        if (times_reliable) try span(w, opened, e.time_us) else try w.writeAll("unknown");
    }
    for (events[index + 1 ..]) |n| {
        if (n.adapter == e.adapter and n.kind == .connect) {
            try w.writeAll(" gap=");
            if (times_reliable) try span(w, e.time_us, n.time_us) else try w.writeAll("unknown");
            break;
        }
    }
}

fn writeDropEvents(w: *Writer, result: Result, times_reliable: bool) Writer.Error!void {
    var counts: [256]u32 = @splat(0);
    var links: u32 = 0;
    var drops: u32 = 0;
    for (result.events, 0..) |e, i| {
        switch (e.kind) {
            .connect => {
                links += 1;
                try writeTime(w, e.time_us);
                try w.print(" connect handle={d}\n", .{e.handle});
            },
            .connect_failed => {
                if (e.reason) |r| counts[r] += 1;
                try writeTime(w, e.time_us);
                try w.print(" connect-failed handle={d}", .{e.handle});
                if (e.reason) |r| try w.print(" reason=0x{x:0>2} ({s})", .{ r, reasonName(r) });
                try w.writeByte('\n');
            },
            .controller_closed => {
                drops += 1;
                try writeTime(w, e.time_us);
                try w.print(" controller-closed handle={d}", .{e.handle});
                try writePairing(w, result.events, i, times_reliable);
                try w.writeByte('\n');
            },
            .disconnect => {
                drops += 1;
                if (e.reason) |r| counts[r] += 1;
                try writeTime(w, e.time_us);
                try w.print(" disconnect handle={d}", .{e.handle});
                if (e.reason) |r| try w.print(" reason=0x{x:0>2} ({s})", .{ r, reasonName(r) });
                try writePairing(w, result.events, i, times_reliable);
                try w.writeByte('\n');
            },
        }
    }
    for (result.events, 0..) |e, i| {
        if (e.kind != .connect) continue;
        var ended = false;
        var superseded = false;
        for (result.events[i + 1 ..]) |n| {
            if (n.adapter != e.adapter or n.handle != e.handle) continue;
            if (n.kind == .disconnect or n.kind == .controller_closed) {
                ended = true;
                break;
            }
            if (n.kind == .connect) {
                superseded = true;
                break;
            }
        }
        // A second connect replaces this link in decode's open set; its fate
        // is not "still up", whatever the records end at.
        if (!ended and !superseded and result.final_us != null) {
            try writeTime(w, e.time_us);
            try w.print(" still-up handle={d} up=", .{e.handle});
            if (times_reliable) {
                try span(w, e.time_us, result.final_us);
            } else {
                try w.writeAll("unknown");
            }
            try w.writeAll(" (as far as the records go)\n");
        }
    }
    // A tally over damaged or out-of-order records is not a total the file can vouch
    // for: a lone truncated/unknown file must never read as "0 links, 0 drops".
    if (!times_reliable) return;
    try w.print("total: {d} links, {d} drops; distinct reasons:", .{ links, drops });
    var any = false;
    for (0..256) |r| {
        if (counts[r] == 0) continue;
        const code: u8 = @intCast(r);
        try w.print(" 0x{x:0>2} ({s}) x{d}", .{ code, reasonName(code), counts[r] });
        any = true;
    }
    if (!any) try w.writeAll(" none");
    try w.writeByte('\n');
}

pub fn dropsReport(w: *Writer, name: []const u8, result: Result) Writer.Error!bool {
    var problems = result.problems;
    const reliable = problems.count() == 0;
    try writeDropEvents(w, result, reliable);
    const clean = problems.count() == 0;
    if (!clean) {
        try w.print("UNKNOWN {s}: ", .{name});
        var iterator = problems.iterator();
        var separator: []const u8 = "";
        while (iterator.next()) |p| {
            try w.print("{s}{s}", .{ separator, p.text() });
            separator = "; ";
        }
        try w.writeByte('\n');
    }
    if (result.final_us != null) {
        try w.print("{s}: records from ", .{name});
        try writeTime(w, result.first_us);
        try w.writeAll(" to ");
        try writeTime(w, result.final_us);
        try w.writeAll("; UNKNOWN after that (btsnoop has no end marker)\n");
    }
    return clean;
}

/// The row 1.2 report over many capture files: one combined drop list, so a link whose
/// connect is in an earlier file pairs with its disconnect in a later one, the reason
/// tally is over all of them, and the span is honest about gaps between files. Per file
/// it still says what it covers and what it cannot vouch for; a file with problems makes
/// the whole report UNKNOWN (exit 3 via the caller), never a clean "no drops".
pub fn dropsReportFiles(arena: Allocator, w: *Writer, names: []const []const u8, results: []const Result) (Writer.Error || Allocator.Error)!bool {
    var events: std.ArrayList(Event) = .empty;
    var offset: usize = 0;
    for (results) |r| {
        try events.appendSlice(arena, r.events);
        // A controller close in this file killed links it may not have opened:
        // decode only synthesized endings for its own open links. Pair any still-open
        // link of that adapter, opened before this file, with an ending now.
        const file_start = offset;
        for (r.closes) |close| {
            var local: std.ArrayList(struct { adapter: u16, handle: u16 }) = .empty;
            for (events.items[0 .. offset + close.at], 0..) |e, at| {
                switch (e.kind) {
                    // Only links opened in an earlier file need a synthesized ending:
                    // decode already ended the ones this file opened. A connect
                    // supersedes any earlier open link on the same (adapter, handle)
                    // (as in decode's open set): evict it, in this file too, or a
                    // cross-file close synthesizes a second controller-closed for
                    // the superseded link (ac9ec52 fixed this in still-up only).
                    .connect => {
                        for (local.items, 0..) |link, li| {
                            if (link.adapter == e.adapter and link.handle == e.handle) {
                                _ = local.orderedRemove(li);
                                break;
                            }
                        }
                        if (at < file_start) try local.append(arena, .{ .adapter = e.adapter, .handle = e.handle });
                    },
                    .disconnect, .controller_closed => {
                        for (local.items, 0..) |link, li| {
                            if (link.adapter == e.adapter and link.handle == e.handle) {
                                _ = local.orderedRemove(li);
                                break;
                            }
                        }
                    },
                    .connect_failed => {},
                }
            }
            var synthetic: std.ArrayList(Event) = .empty;
            for (local.items) |link| {
                if (link.adapter == close.adapter) {
                    try synthetic.append(arena, .{ .time_us = close.time_us, .kind = .controller_closed, .handle = link.handle, .adapter = link.adapter });
                }
            }
            if (synthetic.items.len > 0) {
                const at = offset + close.at;
                try events.insertSlice(arena, at, synthetic.items);
                offset += synthetic.items.len;
            }
        }
        offset += r.events.len;
    }
    var first_us: ?i64 = null;
    var final_us: ?i64 = null;
    var problems: std.EnumSet(Problem) = .empty;
    for (results) |r| {
        problems = problems.unionWith(r.problems);
        if (r.first_us) |t| first_us = if (first_us) |f| @min(f, t) else t;
        if (r.final_us) |t| final_us = if (final_us) |f| @max(f, t) else t;
    }
    // Files given out of time order cannot be paired honestly: consecutive files
    // must not go backwards. Report it as UNKNOWN, never a clean reversed span.
    // The same sub-ms non-link recorder jitter decode tolerates inside one file
    // can fall across a rotation boundary; tolerate that only when no link event
    // in the later file predates the earlier file's latest record.
    var out_of_order = false;
    var prev_final: ?i64 = null;
    for (results) |r| {
        if (prev_final) |pf| {
            if (r.first_us) |t| if (t < pf) {
                const link_reversed = if (r.earliest_link_us) |lt| lt < pf else false;
                if (link_reversed or pf - t >= jitter_us) out_of_order = true;
            };
        }
        if (r.final_us != null) prev_final = r.final_us;
    }
    const clean = problems.count() == 0 and !out_of_order;
    const reliable = problems.count() == 0 and !out_of_order;
    const combined: Result = .{ .events = events.items, .problems = .empty, .first_us = first_us, .final_us = final_us };
    try writeDropEvents(w, combined, reliable);
    if (out_of_order) try w.writeAll("UNKNOWN: files are not in time order; pairing and span are unreliable\n");
    for (names, results) |name, r| {
        if (r.problems.count() != 0) {
            try w.print("UNKNOWN {s}: ", .{name});
            var it = r.problems.iterator();
            var sep: []const u8 = "";
            while (it.next()) |p| {
                try w.print("{s}{s}", .{ sep, p.text() });
                sep = "; ";
            }
            try w.writeByte('\n');
        }
        if (r.final_us != null) {
            try w.print("{s}: records from ", .{name});
            try writeTime(w, r.first_us);
            try w.writeAll(" to ");
            try writeTime(w, r.final_us);
            try w.writeAll("; UNKNOWN after that (btsnoop has no end marker)\n");
        }
    }
    if (names.len > 1 and first_us != null) {
        try w.writeAll("combined span: ");
        try writeTime(w, first_us);
        try w.writeAll(" to ");
        try writeTime(w, final_us);
        try w.writeAll("; gaps between files are UNKNOWN unless a record covers them\n");
    }
    return clean;
}

/// Print one file's events and what they cover. Returns false when the file is damaged.
pub fn report(w: *Writer, name: []const u8, result: Result) Writer.Error!bool {
    for (result.events) |e| {
        try writeTime(w, e.time_us);
        try w.writeByte(' ');
        for (@tagName(e.kind)) |c| try w.writeByte(if (c == '_') '-' else c);
        try w.print(" handle={d}", .{e.handle});
        if (e.reason) |r| try w.print(" reason=0x{x:0>2} ({s})", .{ r, reasonName(r) });
        try w.writeByte('\n');
    }
    var problems = result.problems;
    const clean = problems.count() == 0;
    if (!clean) {
        try w.print("UNKNOWN {s}: ", .{name});
        var iterator = problems.iterator();
        var separator: []const u8 = "";
        while (iterator.next()) |p| {
            try w.print("{s}{s}", .{ separator, p.text() });
            separator = "; ";
        }
        try w.writeByte('\n');
    }
    if (result.final_us != null) {
        try w.print("{s}: {d} link events in records from ", .{ name, result.events.len });
        try writeTime(w, result.first_us);
        try w.writeAll(" to ");
        try writeTime(w, result.final_us);
        try w.writeAll("; UNKNOWN after that (btsnoop has no end marker)\n");
    }
    return clean;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var file_writer: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const w = &file_writer.interface;
    var status: u8 = 0;
    var files = args[@min(args.len, 1)..];
    var paired = false;
    if (files.len > 0 and std.mem.eql(u8, files[0], "drops")) {
        paired = true;
        files = files[1..];
    }
    if (files.len == 0) {
        try w.writeAll("usage: btsnoop [drops] FILE...\n");
        status = 3;
    }
    if (paired) {
        var names: std.ArrayList([]const u8) = .empty;
        var results: std.ArrayList(Result) = .empty;
        for (files) |path| {
            const name = std.fs.path.basename(path);
            if (std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(1 << 30))) |data| {
                try names.append(arena, name);
                try results.append(arena, try decode(arena, data));
            } else |err| {
                try w.print("UNKNOWN {s}: unreadable: {t}\n", .{ name, err });
                status = 3;
            }
        }
        if (names.items.len > 0 and !try dropsReportFiles(arena, w, names.items, results.items)) status = 3;
    } else {
        for (files) |path| {
            const name = std.fs.path.basename(path);
            if (std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(1 << 30))) |data| {
                if (!try report(w, name, try decode(arena, data))) status = 3;
            } else |err| {
                try w.print("UNKNOWN {s}: unreadable: {t}\n", .{ name, err });
                status = 3;
            }
        }
    }
    try w.flush();
    return status;
}

// Tests: synthetic captures only.

const testing = std.testing;

fn record(comptime flags: u32, comptime packet: []const u8, comptime second: i64, comptime drops: u32) *const [24 + packet.len]u8 {
    return recordUs(flags, packet, second * 1_000_000, drops);
}

fn recordUs(comptime flags: u32, comptime packet: []const u8, comptime micros: i64, comptime drops: u32) *const [24 + packet.len]u8 {
    return comptime blk: {
        var head: [24]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], packet.len, .big);
        std.mem.writeInt(u32, head[4..8], packet.len, .big);
        std.mem.writeInt(u32, head[8..12], flags, .big);
        std.mem.writeInt(u32, head[12..16], drops, .big);
        std.mem.writeInt(i64, head[16..24], epoch_us + micros, .big);
        break :blk &(head ++ packet[0..packet.len].*);
    };
}

const monitor_header = magic ++ "\x00\x00\x00\x01\x00\x00\x07\xd1";
const h4_header = magic ++ "\x00\x00\x00\x01\x00\x00\x03\xea";
const nul: [15]u8 = @splat(0);

const connect_event = "\x03\x0b\x00\x0b\x00" ++ nul[0..6] ++ "\x01\x00";
const disconnect_event = "\x05\x04\x00\x0b\x00\x08";
const failed_event = "\x03\x0b\x04\x00\x00" ++ nul[0..6] ++ "\x01\x00";

fn expectReport(data: []const u8, clean: bool, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [1024]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try testing.expectEqual(clean, try report(&w, "cap", try decode(arena.allocator(), data)));
    try testing.expectEqualStrings(expected, w.buffered());
}

test "lists connects, disconnects and failures" {
    try expectReport(
        monitor_header ++ record(3, connect_event, 1, 0) ++ record(3, disconnect_event, 2, 0) ++ record(3, failed_event, 3, 0),
        true,
        \\1970-01-01T00:00:01.000Z connect handle=11
        \\1970-01-01T00:00:02.000Z disconnect handle=11 reason=0x08 (connection timeout (link lost))
        \\1970-01-01T00:00:03.000Z connect-failed handle=0 reason=0x04 (page timeout)
        \\cap: 3 link events in records from 1970-01-01T00:00:01.000Z to 1970-01-01T00:00:03.000Z; UNKNOWN after that (btsnoop has no end marker)
        \\
        ,
    );
}

test "the speaker ends a link itself, remote user terminated, and the next connect is listed" {
    // Replays the failure in the 2026-12-16 03:24 recording: a link up for six seconds, dropped by
    // the speaker (reason 0x13), then a new one. Shaped like the capture, with no address in it.
    const remote_terminated = "\x05\x04\x00\x0b\x00\x13";
    try expectReport(monitor_header ++ record(3, connect_event, 14, 0) ++ record(3, remote_terminated, 20, 0) ++ record(3, connect_event, 35, 0), true,
        \\1970-01-01T00:00:14.000Z connect handle=11
        \\1970-01-01T00:00:20.000Z disconnect handle=11 reason=0x13 (remote user terminated)
        \\1970-01-01T00:00:35.000Z connect handle=11
        \\cap: 3 link events in records from 1970-01-01T00:00:14.000Z to 1970-01-01T00:00:35.000Z; UNKNOWN after that (btsnoop has no end marker)
        \\
    );
}

test "drops pairs each connect with its end, uptime, gap and reason tally" {
    const remote_terminated = "\x05\x04\x00\x0b\x00\x13";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data = monitor_header ++ record(3, connect_event, 0, 0) ++ record(3, remote_terminated, 65, 0) ++ record(3, connect_event, 125, 0) ++ record(3, disconnect_event, 3725, 0);
    try testing.expect(try dropsReport(&w, "cap", try decode(arena.allocator(), data)));
    try testing.expectEqualStrings(
        \\1970-01-01T00:00:00.000Z connect handle=11
        \\1970-01-01T00:01:05.000Z disconnect handle=11 reason=0x13 (remote user terminated) up=1m05s gap=1m00s
        \\1970-01-01T00:02:05.000Z connect handle=11
        \\1970-01-01T01:02:05.000Z disconnect handle=11 reason=0x08 (connection timeout (link lost)) up=1h00m
        \\total: 2 links, 2 drops; distinct reasons: 0x08 (connection timeout (link lost)) x1 0x13 (remote user terminated) x1
        \\cap: records from 1970-01-01T00:00:00.000Z to 1970-01-01T01:02:05.000Z; UNKNOWN after that (btsnoop has no end marker)
        \\
    , w.buffered());
}

test "drops never calls an open link ended, and damaged input stays UNKNOWN" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [1024]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data = monitor_header ++ record(3, connect_event, 10, 0) ++ record(3, connect_event, 20, 0);
    try testing.expect(try dropsReport(&w, "cap", try decode(arena.allocator(), data)));
    // The @10 connect is superseded by @20 on the same link (builder's attack
    // on bd37428): only the @20 link is still up, for 0s to the last record.
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "still-up handle=11 up=0s (as far as the records go)") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "still-up handle=11 up=10s") == null);
    var w2: Writer = .fixed(&buffer);
    try testing.expect(!try dropsReport(&w2, "cap", try decode(arena.allocator(), data[0 .. data.len - 3])));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "UNKNOWN cap: truncated record") != null);
}
test "a connect superseded by a second connect on the same link is not still-up" {
    // Builder's attack on bd37428: the still-up scan breaks at a second connect
    // for the same (adapter, handle) with closed=false, so the superseded first
    // connect printed a definite still-up up= to the final record — alongside
    // the second connect's end. decode itself replaces the open link, and
    // writePairing pairs a disconnect with the latest connect; the first
    // connect's fate is not "still up".
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data = monitor_header ++ record(3, connect_event, 0, 0) ++ record(3, connect_event, 10, 0) ++ record(3, disconnect_event, 30, 0);
    try testing.expect(try dropsReport(&w, "cap", try decode(arena.allocator(), data)));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "up=20s") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "still-up") == null);
}

test "drops pairs by adapter as well as handle" {
    // Breaker, 2026-12-16: decode tracks open links per (adapter, handle), but dropsReport
    // matched handle alone, so the adapter-0 link got up=unknown and a false still-up line.
    const a0: u32 = 3;
    const a1: u32 = (1 << 16) | 3;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data = monitor_header ++ record(a0, connect_event, 0, 0) ++ record(a1, connect_event, 50, 0) ++ record(a1, disconnect_event, 60, 0) ++ record(a0, disconnect_event, 100, 0);
    try testing.expect(try dropsReport(&w, "cap", try decode(arena.allocator(), data)));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "disconnect handle=11 reason=0x08 (connection timeout (link lost)) up=1m40s") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "still-up") == null);
}

test "drops accounts for a link ended by controller close, and does not resurrect it" {
    // Breaker, 2026-12-16: controller-closed got no up/gap and no tally, and a later
    // disconnect reused the dead connect (up=20s across the close) as if the link lived.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data = monitor_header ++ record(3, connect_event, 0, 0) ++ record(9, "", 10, 0) ++ record(3, connect_event, 25, 0) ++ record(3, disconnect_event, 30, 0);
    try testing.expect(try dropsReport(&w, "cap", try decode(arena.allocator(), data)));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "controller-closed handle=11 up=10s gap=15s") != null);
    var w2: Writer = .fixed(&buffer);
    const data2 = monitor_header ++ record(3, connect_event, 0, 0) ++ record(9, "", 10, 0) ++ record(3, disconnect_event, 20, 0);
    try testing.expect(try dropsReport(&w2, "cap", try decode(arena.allocator(), data2)));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "up=unknown (its connect is not in these records)") != null);
}

test "drops never prints a clean tally for a truncated or unknown file" {
    // Novice, 2026-12-17: `drops -- unreadable.snoop` printed
    // "total: 0 links, 0 drops; distinct reasons: none" before the UNKNOWN line,
    // reading like a clean zero for a file the decoder could not read.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const alloc = arena.allocator();
    const truncated = monitor_header ++ record(3, connect_event, 10, 0);
    const truncated_result = [_]Result{try decode(alloc, truncated[0 .. truncated.len - 3])};
    try testing.expect(!try dropsReportFiles(alloc, &w, &.{"unreadable.snoop"}, &truncated_result));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "UNKNOWN unreadable.snoop:") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "total:") == null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "distinct reasons") == null);
    var w2: Writer = .fixed(&buffer);
    const unknown = [_]Result{try decode(alloc, "not a btsnoop file at all")};
    try testing.expect(!try dropsReportFiles(alloc, &w2, &.{"unreadable.snoop"}, &unknown));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "UNKNOWN unreadable.snoop:") != null);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "total:") == null);
}

test "drops over many files pairs across files and tallies once" {
    // Row 1.2 report shape: the connect is in file a, its disconnect in file b. A per-file
    // report called the link still-up in a and up=unknown in b, with two totals.
    const remote_terminated = "\x05\x04\x00\x0b\x00\x13";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data_a = monitor_header ++ record(3, connect_event, 0, 0);
    const data_b = monitor_header ++ record(3, remote_terminated, 120, 0) ++ record(3, connect_event, 180, 0);
    const alloc = arena.allocator();
    const results = [_]Result{ try decode(alloc, data_a), try decode(alloc, data_b) };
    try testing.expect(try dropsReportFiles(alloc, &w, &.{ "a", "b" }, &results));
    try testing.expectEqualStrings(
        \\1970-01-01T00:00:00.000Z connect handle=11
        \\1970-01-01T00:02:00.000Z disconnect handle=11 reason=0x13 (remote user terminated) up=2m00s gap=1m00s
        \\1970-01-01T00:03:00.000Z connect handle=11
        \\1970-01-01T00:03:00.000Z still-up handle=11 up=0s (as far as the records go)
        \\total: 2 links, 1 drops; distinct reasons: 0x13 (remote user terminated) x1
        \\a: records from 1970-01-01T00:00:00.000Z to 1970-01-01T00:00:00.000Z; UNKNOWN after that (btsnoop has no end marker)
        \\b: records from 1970-01-01T00:02:00.000Z to 1970-01-01T00:03:00.000Z; UNKNOWN after that (btsnoop has no end marker)
        \\combined span: 1970-01-01T00:00:00.000Z to 1970-01-01T00:03:00.000Z; gaps between files are UNKNOWN unless a record covers them
        \\
    , w.buffered());
    // A damaged file in the set makes the whole combined report not clean.
    var w2: Writer = .fixed(&buffer);
    const bad = [_]Result{ try decode(alloc, data_a), try decode(alloc, data_b[0 .. data_b.len - 3]) };
    try testing.expect(!try dropsReportFiles(alloc, &w2, &.{ "a", "b" }, &bad));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "UNKNOWN b: truncated record") != null);
}
test "drops over many files pairs a cross-file controller close, and flags reversed files" {
    // Breaker, 2026-12-16: decode synthesizes controller-closed only for links it opened
    // itself, so a close in file b killing a link from file a was lost: the a-link printed
    // still-up up=3m00s and total drops was 0. Reversed file order printed a backwards
    // combined span and still returned clean.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const alloc = arena.allocator();
    const data_a = monitor_header ++ record(3, connect_event, 0, 0);
    const data_b = monitor_header ++ record(9, "", 120, 0) ++ record(3, connect_event, 180, 0);
    const results = [_]Result{ try decode(alloc, data_a), try decode(alloc, data_b) };
    try testing.expect(try dropsReportFiles(alloc, &w, &.{ "a", "b" }, &results));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "00:02:00.000Z controller-closed handle=11 up=2m00s gap=1m00s") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "total: 2 links, 1 drops") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "00:00:00.000Z still-up handle=11") == null);
    var w2: Writer = .fixed(&buffer);
    const reversed = [_]Result{ try decode(alloc, data_b), try decode(alloc, data_a) };
    try testing.expect(!try dropsReportFiles(alloc, &w2, &.{ "b", "a" }, &reversed));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "UNKNOWN: files are not in time order") != null);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "combined span: 1970-01-01T00:02:00.000Z to 1970-01-01T00:00:00.000Z") == null);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "combined span: 1970-01-01T00:00:00.000Z to 1970-01-01T00:03:00.000Z") != null);
}
test "drops over many files: a reversed file's span uses its true extremes, never understates" {
    // Builder's attack on 5dee2a1: first_us/final_us were first/last record times, so a
    // file reversed at its tail (connect@70s, disconnect@80s, benign@60s) made the
    // combined span end at 60s — before records already printed. Spans are now earliest/
    // latest record times; the file is still UNKNOWN via time_reversed.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const alloc = arena.allocator();
    const data_a = monitor_header ++ record(3, connect_event, 0, 0) ++ record(3, disconnect_event, 50, 0);
    const data_b = monitor_header ++ record(3, connect_event, 70, 0) ++ record(3, disconnect_event, 80, 0) ++ record(0, "\x00\x00", 60, 0);
    const results = [_]Result{ try decode(alloc, data_a), try decode(alloc, data_b) };
    try testing.expect(!try dropsReportFiles(alloc, &w, &.{ "a", "b" }, &results));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "UNKNOWN b: record timestamps go backwards") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "b: records from 1970-01-01T00:01:00.000Z to 1970-01-01T00:01:20.000Z") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "combined span: 1970-01-01T00:00:00.000Z to 1970-01-01T00:01:20.000Z") != null);
}

test "drops over many files does not double a same-file controller close" {
    // A close in file b kills the file-a link (decode cannot pair it, dropsReportFiles must)
    // and a link opened in file b itself (decode already ended it). Synthesizing both pairs
    // the file-b link twice: a spurious controller-closed with up=unknown and drops=3.
    const connect22 = "\x03\x0b\x00\x16\x00" ++ nul[0..6] ++ "\x01\x00";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const alloc = arena.allocator();
    const data_a = monitor_header ++ record(3, connect_event, 0, 0);
    const data_b = monitor_header ++ record(3, connect22, 60, 0) ++ record(9, "", 120, 0);
    const results = [_]Result{ try decode(alloc, data_a), try decode(alloc, data_b) };
    try testing.expect(try dropsReportFiles(alloc, &w, &.{ "a", "b" }, &results));
    try testing.expectEqualStrings(
        \\1970-01-01T00:00:00.000Z connect handle=11
        \\1970-01-01T00:01:00.000Z connect handle=22
        \\1970-01-01T00:02:00.000Z controller-closed handle=11 up=2m00s
        \\1970-01-01T00:02:00.000Z controller-closed handle=22 up=1m00s
        \\total: 2 links, 2 drops; distinct reasons: none
        \\a: records from 1970-01-01T00:00:00.000Z to 1970-01-01T00:00:00.000Z; UNKNOWN after that (btsnoop has no end marker)
        \\b: records from 1970-01-01T00:01:00.000Z to 1970-01-01T00:02:00.000Z; UNKNOWN after that (btsnoop has no end marker)
        \\combined span: 1970-01-01T00:00:00.000Z to 1970-01-01T00:02:00.000Z; gaps between files are UNKNOWN unless a record covers them
        \\
    , w.buffered());
}
test "combined close does not resurrect a superseded earlier-file link" {
    // Breaker on ac9ec52: the still-up scan was fixed, but dropsReportFiles'
    // cross-file close tracking appended an earlier-file connect without
    // evicting it when a later file superseded it on the same (adapter, handle).
    // So c2 (a: connect@0, b: connect@60 + close@120) printed 2 controller-closed
    // drops, exit 0, for one close; c1 (a: connect@0,@10 superseding, b: close@120)
    // printed two closes both up=unknown instead of one up=110s.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    const alloc = arena.allocator();
    var w: Writer = .fixed(&buffer);
    const c2a = monitor_header ++ record(3, connect_event, 0, 0);
    const c2b = monitor_header ++ record(3, connect_event, 60, 0) ++ record(9, "", 120, 0);
    const r2 = [_]Result{ try decode(alloc, c2a), try decode(alloc, c2b) };
    try testing.expect(try dropsReportFiles(alloc, &w, &.{ "a", "b" }, &r2));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "controller-closed handle=11 up=1m00s") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "total: 2 links, 1 drops") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "(its connect is not in these records)") == null);
    var w2: Writer = .fixed(&buffer);
    const c1a = monitor_header ++ record(3, connect_event, 0, 0) ++ record(3, connect_event, 10, 0);
    const c1b = monitor_header ++ record(3, "\x00\x00", 119, 0) ++ record(9, "", 120, 0);
    const r1 = [_]Result{ try decode(alloc, c1a), try decode(alloc, c1b) };
    _ = try dropsReportFiles(alloc, &w2, &.{ "a", "b" }, &r1);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "controller-closed handle=11 up=1m50s") != null);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "total: 2 links, 1 drops") != null);
}
test "combined later close does not resurrect a same-file link on another adapter" {
    // Builder re-attacking c84bebb: `offset` grows as synthetics are inserted
    // for a file's closes, so the `at < offset` earlier-file test drifts: a
    // connect in the current file (another adapter, so the first close did not
    // end it) falls before the grown offset when a later close is scanned, and
    // gets a second synthesized controller-closed. a: connect ad0@0.
    // b: connect ad1@10, close ad0@20, close ad1@30. One close per link:
    // 2 links, 2 drops, each up=20s.
    const a1: u32 = (1 << 16) | 3;
    const close1: u32 = (1 << 16) | 9;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    const alloc = arena.allocator();
    var w: Writer = .fixed(&buffer);
    const ca = monitor_header ++ record(3, connect_event, 0, 0);
    const cb = monitor_header ++ record(a1, connect_event, 10, 0) ++ record(9, "", 20, 0) ++ record(close1, "", 30, 0);
    const r = [_]Result{ try decode(alloc, ca), try decode(alloc, cb) };
    try testing.expect(try dropsReportFiles(alloc, &w, &.{ "a", "b" }, &r));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "total: 2 links, 2 drops") != null);
}

test "drops tolerates sub-50ms jitter on a non-link record, but not on a link event" {
    // Breaker, 2026-12-16: the real 2026-12-16 capture has one 669us reversal (a
    // benign HCI event after an ACL record), which made the whole 24h report
    // UNKNOWN despite valid disconnect times. On 2026-12-17 an active audio stream
    // produced benign Number Of Completed Packets reversals up to 1.319 ms, above
    // the old 1 ms line. Jitter on a record that cannot change link state is not a
    // backwards link timeline; a reversed link event or a 50 ms+ reversal stays
    // UNKNOWN (see the 100s/10s test above).
    const benign = "\x01\x00";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data = monitor_header ++ recordUs(3, connect_event, 0, 0) ++ recordUs(0, "\x00\x00", 10_000_000, 0) ++ recordUs(3, benign, 9_999_331, 0) ++ recordUs(3, disconnect_event, 20_000_000, 0);
    try testing.expect(try dropsReport(&w, "cap", try decode(arena.allocator(), data)));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "disconnect handle=11 reason=0x08 (connection timeout (link lost)) up=20s") != null);
    // A real 1.319 ms reversal of a benign event is tolerated too.
    var w3: Writer = .fixed(&buffer);
    const live_shape = monitor_header ++ recordUs(3, connect_event, 0, 0) ++ recordUs(3, "\x13\x05\x01\x08\x00\x01\x00", 10_000_000, 0) ++ recordUs(3, "\x13\x05\x01\x08\x00\x01\x00", 9_998_681, 0) ++ recordUs(3, disconnect_event, 20_000_000, 0);
    try testing.expect(try dropsReport(&w3, "cap", try decode(arena.allocator(), live_shape)));
    var w2: Writer = .fixed(&buffer);
    const link_data = monitor_header ++ recordUs(3, connect_event, 0, 0) ++ recordUs(3, disconnect_event, 10_000_000, 0) ++ recordUs(3, disconnect_event, 9_999_500, 0);
    try testing.expect(!try dropsReport(&w2, "cap", try decode(arena.allocator(), link_data)));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "UNKNOWN cap: record timestamps go backwards") != null);
}

test "drops over many files tolerates boundary jitter only on a non-link record" {
    // Breaker, 2026-12-16: the same sub-millisecond recorder jitter can fall across a
    // rotation boundary. a ends at 10s, b opens with a non-link 500us earlier;
    // tolerate it. A reversed link event or a 50ms+ reversal stays UNKNOWN.
    const benign = "\x01\x00";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var buffer: [4096]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const a = monitor_header ++ recordUs(3, connect_event, 0, 0) ++ recordUs(3, benign, 10_000_000, 0);
    const b = monitor_header ++ recordUs(3, benign, 9_999_500, 0) ++ recordUs(3, disconnect_event, 20_000_000, 0);
    const results = [_]Result{ try decode(alloc, a), try decode(alloc, b) };
    try testing.expect(try dropsReportFiles(alloc, &w, &.{ "a", "b" }, &results));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "up=20s") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "not in time order") == null);

    // Reversed link event at the boundary: UNKNOWN even under 50 ms.
    var w2: Writer = .fixed(&buffer);
    const link_b = monitor_header ++ recordUs(3, disconnect_event, 9_999_500, 0) ++ recordUs(3, connect_event, 20_000_000, 0);
    const link_results = [_]Result{ try decode(alloc, a), try decode(alloc, link_b) };
    try testing.expect(!try dropsReportFiles(alloc, &w2, &.{ "a", "b" }, &link_results));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "files are not in time order") != null);

    // Exactly 50 ms is not sub-50ms: rejected at the boundary and inside a file.
    var w3: Writer = .fixed(&buffer);
    const far_b = monitor_header ++ recordUs(3, benign, 9_950_000, 0) ++ recordUs(3, disconnect_event, 20_000_000, 0);
    const far_results = [_]Result{ try decode(alloc, a), try decode(alloc, far_b) };
    try testing.expect(!try dropsReportFiles(alloc, &w3, &.{ "a", "b" }, &far_results));
    try testing.expect(std.mem.indexOf(u8, w3.buffered(), "files are not in time order") != null);
    var w4: Writer = .fixed(&buffer);
    const within = monitor_header ++ recordUs(3, connect_event, 0, 0) ++ recordUs(3, benign, 10_000_000, 0) ++ recordUs(3, benign, 9_950_000, 0);
    try testing.expect(!try dropsReport(&w4, "cap", try decode(alloc, within)));
    try testing.expect(std.mem.indexOf(u8, w4.buffered(), "record timestamps go backwards") != null);
}

test "drops flags within-file backwards timestamps as UNKNOWN, never clean" {
    // Breaker, 2026-12-16: records at 100s then 10s printed a backwards span
    // ("records from ...01:40 to ...00:10") and up=unknown, yet came back clean
    // (exit 0) — the same reversed-time hole bd9eab4 closed cross-file, inside one file.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data = monitor_header ++ record(3, connect_event, 100, 0) ++ record(3, disconnect_event, 10, 0);
    try testing.expect(!try dropsReport(&w, "cap", try decode(arena.allocator(), data)));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "UNKNOWN cap: record timestamps go backwards") != null);
}

test "still-up in a reversed file prints up=unknown, never a definite span" {
    // Breaker nuance on 943c59c: final_us is now the max record time, so a reversed
    // file printed a definite still-up up=20s while UNKNOWN/exit 3. Ordering is
    // unreliable, so the span must be unknown; a clean still-up stays definite.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data = monitor_header ++ record(3, connect_event, 0, 0) ++ record(3, failed_event, 20, 0) ++ record(3, failed_event, 10, 0);
    try testing.expect(!try dropsReport(&w, "cap", try decode(arena.allocator(), data)));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "still-up handle=11 up=unknown") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "still-up handle=11 up=20s") == null);
    var w2: Writer = .fixed(&buffer);
    const clean_data = monitor_header ++ record(3, connect_event, 0, 0) ++ record(3, failed_event, 20, 0);
    try testing.expect(try dropsReport(&w2, "cap", try decode(arena.allocator(), clean_data)));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "still-up handle=11 up=20s") != null);
}

test "paired up= and gap= are unknown in a reversed file, definite when clean" {
    // Breaker on 6f1f9ad: still-up was gated to up=unknown, but writePairing
    // still printed definite positive spans in a reversed file (exit 3):
    // connect 0s, fail 20s, disconnect 10s printed up=10s; a reversed pair
    // printed up=unknown gap=30s on the same line. Multi-file out-of-order
    // showed the same. Negative spans already printed unknown via span().
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data = monitor_header ++ record(3, connect_event, 0, 0) ++ record(3, failed_event, 20, 0) ++ record(3, disconnect_event, 10, 0) ++ record(3, connect_event, 40, 0);
    try testing.expect(!try dropsReport(&w, "cap", try decode(arena.allocator(), data)));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "up=unknown gap=unknown") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "up=10s") == null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "gap=30s") == null);
    var w2: Writer = .fixed(&buffer);
    const clean_data = monitor_header ++ record(3, connect_event, 0, 0) ++ record(3, disconnect_event, 10, 0) ++ record(3, connect_event, 40, 0);
    try testing.expect(try dropsReport(&w2, "cap", try decode(arena.allocator(), clean_data)));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "up=10s gap=30s") != null);
}

test "a connect with a bad timestamp is in the records, not missing" {
    // Builder's attack on 9992ac7: opened was the connect's ?time_us, so a
    // connect whose timestamp is nonsense looked like no connect at all and
    // printed "up=unknown (its connect is not in these records)" — false.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const data = monitor_header ++ record(3, connect_event, -1, 0) ++ record(3, disconnect_event, 10, 0);
    try testing.expect(!try dropsReport(&w, "cap", try decode(arena.allocator(), data)));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "up=unknown") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "(its connect is not in these records)") == null);
    // A disconnect with no connect anywhere still says so.
    var w2: Writer = .fixed(&buffer);
    const data2 = monitor_header ++ record(3, disconnect_event, 10, 0);
    try testing.expect(try dropsReport(&w2, "cap", try decode(arena.allocator(), data2)));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "up=unknown (its connect is not in these records)") != null);
}
test "definite spans vanish when packets were lost or cut, and gap stays on its adapter" {
    // Breaker on 3fc9567: reliable only gated time_reversed/bad_timestamp, so
    // recorder_dropped, event_cut_short and short_event still printed definite
    // up=/gap= under UNKNOWN/exit 3 — a dropped disconnect+reconnect inside the
    // span makes the paired up/gap invented, same class as the reversed fix.
    // Also gap= took the next connect on any adapter.
    const a1: u32 = (1 << 16) | 3;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [2048]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const dropped = monitor_header ++ record(3, connect_event, 0, 0) ++ record(3, disconnect_event, 60, 1) ++ record(3, connect_event, 90, 0);
    try testing.expect(!try dropsReport(&w, "cap", try decode(arena.allocator(), dropped)));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "up=unknown gap=unknown") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "up=1m00s") == null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "gap=30s") == null);
    var w2: Writer = .fixed(&buffer);
    const cross = monitor_header ++ record(3, connect_event, 0, 0) ++ record(3, disconnect_event, 10, 0) ++ record(a1, connect_event, 70, 0);
    try testing.expect(try dropsReport(&w2, "cap", try decode(arena.allocator(), cross)));
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "gap=") == null);
}

test "dropsReport survives mutated bytes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const whole = monitor_header ++ record(3, connect_event, 1, 0) ++ record(3, disconnect_event, 2, 0);
    var copy = whole[0..whole.len].*;
    var buffer: [2048]u8 = undefined;
    for (0..copy.len) |i| {
        for ([_]u8{ 0x00, 0x01, 0x7f, 0x80, 0xff }) |byte| {
            copy = whole[0..whole.len].*;
            copy[i] = byte;
            var w: Writer = .fixed(&buffer);
            _ = try dropsReport(&w, "cap", try decode(arena.allocator(), &copy));
        }
        var w: Writer = .fixed(&buffer);
        _ = try dropsReport(&w, "cap", try decode(arena.allocator(), whole[0..i]));
    }
}

test "a cut between records never reads as covering what was cut off" {
    // The disconnect at second 9 is lost; the output must stop its claim at second 1.
    try expectReport(monitor_header ++ record(3, connect_event, 1, 0), true,
        \\1970-01-01T00:00:01.000Z connect handle=11
        \\cap: 1 link events in records from 1970-01-01T00:00:01.000Z to 1970-01-01T00:00:01.000Z; UNKNOWN after that (btsnoop has no end marker)
        \\
    );
}

test "H4 and LE connection complete" {
    const le = "\x04\x3e\x13\x01\x00\x40\x00" ++ nul[0..15];
    try expectReport(h4_header ++ record(3, le, 0, 0), true,
        \\1970-01-01T00:00:00.000Z connect handle=64
        \\cap: 1 link events in records from 1970-01-01T00:00:00.000Z to 1970-01-01T00:00:00.000Z; UNKNOWN after that (btsnoop has no end marker)
        \\
    );
}

test "a closing controller ends its open links" {
    try expectReport(monitor_header ++ record(3, connect_event, 1, 0) ++ record(9, "", 5, 0), true,
        \\1970-01-01T00:00:01.000Z connect handle=11
        \\1970-01-01T00:00:05.000Z controller-closed handle=11
        \\cap: 2 link events in records from 1970-01-01T00:00:01.000Z to 1970-01-01T00:00:05.000Z; UNKNOWN after that (btsnoop has no end marker)
        \\
    );
}

test "truncated, unknown, empty and lossy files are never clean" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const whole = monitor_header ++ record(3, connect_event, 1, 0) ++ record(3, disconnect_event, 2, 0);
    const cases = [_]struct { []const u8, Problem }{
        .{ "", .not_btsnoop },
        .{ "hello", .not_btsnoop },
        .{ magic ++ "\x00\x00\x00\x01\x00\x00\x27\x0f", .unknown_format },
        .{ monitor_header, .no_packets },
        .{ whole[0 .. whole.len - 3], .truncated_record },
        .{ whole ++ nul[0..5], .truncated_header },
        .{ monitor_header ++ record(3, connect_event, 1, 2), .recorder_dropped },
        .{ monitor_header ++ record(3, connect_event[0..5], 1, 0), .short_event },
        .{ monitor_header ++ record(3, connect_event, -1, 0), .bad_timestamp },
    };
    for (cases) |case| {
        const result = try decode(arena.allocator(), case[0]);
        try testing.expect(result.problems.contains(case[1]));
    }
}

test "any damaged or cut input decodes without crashing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const whole = monitor_header ++ record(3, connect_event, 1, 0) ++ record(3, disconnect_event, 2, 0);
    var copy = whole[0..whole.len].*;
    var buffer: [2048]u8 = undefined;
    for (0..copy.len) |i| {
        for ([_]u8{ 0x00, 0x01, 0x7f, 0x80, 0xff }) |byte| {
            copy = whole[0..whole.len].*;
            copy[i] = byte;
            var w: Writer = .fixed(&buffer);
            _ = try report(&w, "cap", try decode(arena.allocator(), &copy));
        }
        _ = try decode(arena.allocator(), whole[0..i]);
    }
}

test "breaker fuzz: closes end exactly the globally open links, none orphaned" {
    // Breaker 2026-12-16: random multi-file sequences over adapters/handles.
    // Reference: concatenated timeline; connect supersedes same (adapter,handle),
    // disconnect removes, close (op 1/9) ends all open same-adapter links.
    // Asserts: link/disconnect/controller-closed counts, still-up count vs final
    // open set, no orphaned controller-closed, orphan disconnect markers, and
    // every paired up=<seconds>s value from the reference timeline.
    const Act = enum { connect, disconnect, failed, close };
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rand = prng.random();
    var seed: i64 = 0;
    for (0..3000) |case| {
        seed += 1000;
        const alloc_arena = testing.allocator;
        _ = alloc_arena;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const nfiles = 1 + rand.intRangeLessThan(usize, 0, 3);
        var results: std.ArrayList(Result) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        // reference open set
        var open: std.ArrayList(struct { a: u16, h: u16, t: i64 }) = .empty;
        var exp_ups: std.ArrayList([]const u8) = .empty;
        var exp_links: usize = 0;
        var exp_disc: usize = 0;
        var exp_cc: usize = 0;
        var exp_disc_orphan: usize = 0;
        var t: i64 = seed;
        for (0..nfiles) |fi| {
            var buf: std.ArrayList(u8) = .empty;
            try buf.appendSlice(alloc, monitor_header);
            const nrec = 1 + rand.intRangeLessThan(usize, 0, 8);
            for (0..nrec) |ri| {
                t += 1 + @as(i64, @intCast(rand.intRangeLessThan(u8, 0, 5)));
                const ad: u16 = rand.intRangeLessThan(u16, 0, 2);
                const hd: u16 = if (rand.boolean()) 11 else 12;
                const choice = rand.intRangeLessThan(u8, 0, 10);
                var act: Act = if (choice < 4) .connect else if (choice < 7) .disconnect else if (choice < 8) .failed else .close;
                if (ri == 0 and act == .close) act = .connect;
                const close_op: u32 = if (act == .close) (if (rand.boolean()) 1 else 9) else 3;
                const flags: u32 = (@as(u32, ad) << 16) | close_op;
                const packet: []const u8 = switch (act) {
                    .close => "",
                    .connect => blk: {
                        var p: [13]u8 = connect_event[0..13].*;
                        std.mem.writeInt(u16, p[3..5], hd, .little);
                        break :blk try alloc.dupe(u8, &p);
                    },
                    .disconnect => blk: {
                        var p: [6]u8 = disconnect_event[0..6].*;
                        std.mem.writeInt(u16, p[3..5], hd, .little);
                        break :blk try alloc.dupe(u8, &p);
                    },
                    .failed => blk: {
                        var p: [13]u8 = failed_event[0..13].*;
                        std.mem.writeInt(u16, p[3..5], hd, .little);
                        break :blk try alloc.dupe(u8, &p);
                    },
                };
                // reference update
                switch (act) {
                    .connect => {
                        exp_links += 1;
                        for (open.items, 0..) |o, oi| if (o.a == ad and o.h == hd) {
                            _ = open.orderedRemove(oi);
                            break;
                        };
                        try open.append(alloc, .{ .a = ad, .h = hd, .t = t });
                    },
                    .disconnect => {
                        exp_disc += 1;
                        var hit = false;
                        for (open.items, 0..) |o, oi| if (o.a == ad and o.h == hd) {
                            const up: i64 = t - o.t;
                            var ub: [32]u8 = undefined;
                            const us = try std.fmt.bufPrint(&ub, "up={d}s", .{up});
                            try exp_ups.append(alloc, try alloc.dupe(u8, us));
                            _ = open.orderedRemove(oi);
                            hit = true;
                            break;
                        };
                        if (!hit) exp_disc_orphan += 1;
                    },
                    .failed => {},
                    .close => {
                        var i: usize = 0;
                        while (i < open.items.len) {
                            if (open.items[i].a != ad) {
                                i += 1;
                                continue;
                            }
                            const gone = open.orderedRemove(i);
                            const up: i64 = t - gone.t;
                            var ub: [32]u8 = undefined;
                            const us2 = try std.fmt.bufPrint(&ub, "up={d}s", .{up});
                            try exp_ups.append(alloc, try alloc.dupe(u8, us2));
                            exp_cc += 1;
                        }
                    },
                }
                var head: [24]u8 = undefined;
                std.mem.writeInt(u32, head[0..4], @intCast(packet.len), .big);
                std.mem.writeInt(u32, head[4..8], @intCast(packet.len), .big);
                std.mem.writeInt(u32, head[8..12], flags, .big);
                std.mem.writeInt(u32, head[12..16], 0, .big);
                std.mem.writeInt(i64, head[16..24], epoch_us + t * 1_000_000, .big);
                try buf.appendSlice(alloc, &head);
                try buf.appendSlice(alloc, packet);
            }
            try names.append(alloc, "f");
            _ = fi;
            try results.append(alloc, try decode(alloc, buf.items));
        }
        var outbuf: [65536]u8 = undefined;
        var w: Writer = .fixed(&outbuf);
        const clean = try dropsReportFiles(alloc, &w, names.items, results.items);
        try testing.expect(clean);
        const out = w.buffered();
        // counts via substring length difference trick
        const countSub = struct {
            fn c(hay: []const u8, needle: []const u8) usize {
                var n: usize = 0;
                var pos: usize = 0;
                while (std.mem.indexOfPos(u8, hay, pos, needle)) |ix| {
                    n += 1;
                    pos = ix + needle.len;
                }
                return n;
            }
        }.c;
        errdefer std.debug.print("case {d} failed\n{s}\n", .{ case, out });
        try testing.expectEqual(exp_links, countSub(out, " connect handle="));
        try testing.expectEqual(exp_cc, countSub(out, " controller-closed handle="));
        try testing.expectEqual(exp_disc, countSub(out, " disconnect handle="));
        try testing.expectEqual(open.items.len, countSub(out, " still-up handle="));
        // no orphaned controller-closed: locate each cc line, check its line
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, out, pos, "controller-closed")) |ix| {
            const eol = std.mem.indexOfScalarPos(u8, out, ix, '\n') orelse out.len;
            try testing.expect(std.mem.indexOf(u8, out[ix..eol], "not in these records") == null);
            pos = eol;
        }
        try testing.expect(std.mem.indexOf(u8, out, "total: ") != null);
        try testing.expectEqual(exp_disc_orphan, countSub(out, "its connect is not in these records"));
        for (exp_ups.items) |eu| try testing.expect(countSub(out, eu) >= 1);
    }
}
