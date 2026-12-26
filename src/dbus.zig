//! The little of D-Bus that talking to BlueZ needs: log in to a bus over its unix socket, call a
//! method, read the reply. Every call has a deadline, so a service that never answers cannot stall
//! the caller. Signals and replies to other calls are skipped.
//!
//! Wire format: https://dbus.freedesktop.org/doc/dbus-specification.html
const std = @import("std");
const Io = std.Io;
const Endian = std.builtin.Endian;

pub const system_bus = "/run/dbus/system_bus_socket";

pub const Call = struct {
    destination: []const u8,
    path: []const u8,
    interface: []const u8,
    member: []const u8,
    /// The one string argument, if the method takes one.
    arg: ?[]const u8 = null,
};

pub const Reply = struct {
    body: []const u8,
    signature: []const u8,
    endian: Endian,

    pub fn cursor(r: Reply) Cursor {
        return .{ .data = r.body, .endian = r.endian };
    }
};

/// Reads marshalled values. Alignment counts from the start of `data`.
pub const Cursor = struct {
    data: []const u8,
    pos: usize = 0,
    endian: Endian = .little,

    pub fn alignTo(c: *Cursor, n: usize) error{BadMessage}!void {
        const next = std.mem.alignForward(usize, c.pos, n);
        if (next > c.data.len) return error.BadMessage;
        c.pos = next;
    }

    fn take(c: *Cursor, n: usize) error{BadMessage}![]const u8 {
        if (n > c.data.len - c.pos) return error.BadMessage;
        defer c.pos += n;
        return c.data[c.pos..][0..n];
    }

    pub fn byte(c: *Cursor) error{BadMessage}!u8 {
        return (try c.take(1))[0];
    }

    pub fn uint32(c: *Cursor) error{BadMessage}!u32 {
        try c.alignTo(4);
        return std.mem.readInt(u32, (try c.take(4))[0..4], c.endian);
    }

    /// A string or an object path.
    pub fn string(c: *Cursor) error{BadMessage}![]const u8 {
        const s = try c.take(try c.uint32());
        _ = try c.byte();
        return s;
    }

    pub fn signature(c: *Cursor) error{BadMessage}![]const u8 {
        const s = try c.take(try c.byte());
        _ = try c.byte();
        return s;
    }

    /// Enter an array whose elements align to `element`; returns the position where it ends.
    pub fn array(c: *Cursor, element: usize) error{BadMessage}!usize {
        const len = try c.uint32();
        try c.alignTo(element);
        if (len > c.data.len - c.pos) return error.BadMessage;
        return c.pos + len;
    }

    /// Step over one value of the single complete type `sig`.
    pub fn skip(c: *Cursor, sig: []const u8) error{BadMessage}!void {
        return c.skipDepth(sig, 0);
    }

    fn skipDepth(c: *Cursor, sig: []const u8, depth: u8) error{BadMessage}!void {
        if (sig.len == 0 or depth > 32) return error.BadMessage;
        switch (sig[0]) {
            'y' => _ = try c.take(1),
            'n', 'q' => {
                try c.alignTo(2);
                _ = try c.take(2);
            },
            'b', 'i', 'u', 'h' => _ = try c.uint32(),
            'x', 't', 'd' => {
                try c.alignTo(8);
                _ = try c.take(8);
            },
            's', 'o' => _ = try c.string(),
            'g' => _ = try c.signature(),
            'v' => try c.skipDepth(try c.signature(), depth + 1),
            'a' => {
                if (sig.len < 2) return error.BadMessage;
                c.pos = try c.array(alignment(sig[1]));
            },
            '(', '{' => {
                const close: u8 = if (sig[0] == '(') ')' else '}';
                if (sig.len < 2 or sig[sig.len - 1] != close) return error.BadMessage;
                try c.alignTo(8);
                var rest = sig[1 .. sig.len - 1];
                while (rest.len > 0) {
                    const n = try typeLen(rest);
                    try c.skipDepth(rest[0..n], depth + 1);
                    rest = rest[n..];
                }
            },
            else => return error.BadMessage,
        }
    }
};

fn alignment(code: u8) usize {
    return switch (code) {
        'n', 'q' => 2,
        'b', 'i', 'u', 'h', 's', 'o', 'a' => 4,
        'x', 't', 'd', '(', '{' => 8,
        else => 1,
    };
}

/// Length of the first complete type in `sig`.
fn typeLen(sig: []const u8) error{BadMessage}!usize {
    var i: usize = 0;
    while (i < sig.len and sig[i] == 'a') i += 1;
    var open: usize = 0;
    while (i < sig.len) : (i += 1) {
        switch (sig[i]) {
            '(', '{' => open += 1,
            ')', '}' => open = std.math.sub(usize, open, 1) catch return error.BadMessage,
            else => {},
        }
        if (open == 0) return i + 1;
    }
    return error.BadMessage;
}

/// Marshals into a fixed buffer.
pub const Builder = struct {
    buf: []u8,
    len: usize = 0,

    pub fn alignTo(b: *Builder, n: usize) error{NoSpace}!void {
        const next = std.mem.alignForward(usize, b.len, n);
        if (next > b.buf.len) return error.NoSpace;
        @memset(b.buf[b.len..next], 0);
        b.len = next;
    }

    pub fn bytes(b: *Builder, s: []const u8) error{NoSpace}!void {
        if (s.len > b.buf.len - b.len) return error.NoSpace;
        @memcpy(b.buf[b.len..][0..s.len], s);
        b.len += s.len;
    }

    pub fn uint32(b: *Builder, v: u32) error{NoSpace}!void {
        try b.alignTo(4);
        var le: [4]u8 = undefined;
        std.mem.writeInt(u32, &le, v, .little);
        try b.bytes(&le);
    }

    pub fn string(b: *Builder, s: []const u8) error{NoSpace}!void {
        try b.uint32(@intCast(s.len));
        try b.bytes(s);
        try b.bytes(&.{0});
    }

    pub fn signature(b: *Builder, s: []const u8) error{NoSpace}!void {
        try b.bytes(&.{@intCast(s.len)});
        try b.bytes(s);
        try b.bytes(&.{0});
    }

    fn field(b: *Builder, code: u8, sig: []const u8, value: []const u8) error{NoSpace}!void {
        try b.alignTo(8);
        try b.bytes(&.{code});
        try b.signature(sig);
        try b.string(value);
    }
};

const method_call = 1;
const method_return = 2;
const error_reply = 3;

/// A method call with at most one string argument, which is all we make.
pub fn encodeCall(buf: []u8, serial: u32, call: Call) error{NoSpace}![]const u8 {
    var b: Builder = .{ .buf = buf };
    try b.bytes(&.{ 'l', method_call, 0, 1 });
    try b.uint32(0); // body length
    try b.uint32(serial);
    try b.uint32(0); // header fields length, patched below
    const start = b.len;
    try b.field(1, "o", call.path);
    try b.field(2, "s", call.interface);
    try b.field(3, "s", call.member);
    try b.field(6, "s", call.destination);
    if (call.arg != null) {
        try b.alignTo(8);
        try b.bytes(&.{8});
        try b.signature("g");
        try b.signature("s");
    }
    std.mem.writeInt(u32, buf[12..16], @intCast(b.len - start), .little);
    try b.alignTo(8);
    if (call.arg) |arg| {
        const body = b.len;
        try b.string(arg);
        std.mem.writeInt(u32, buf[4..8], @intCast(b.len - body), .little);
    }
    return buf[0..b.len];
}

const Header = struct {
    kind: u8,
    endian: Endian,
    body_len: u32,
    fields_len: u32,

    fn parse(fixed: *const [16]u8) error{BadMessage}!Header {
        const endian: Endian = switch (fixed[0]) {
            'l' => .little,
            'B' => .big,
            else => return error.BadMessage,
        };
        return .{
            .kind = fixed[1],
            .endian = endian,
            .body_len = std.mem.readInt(u32, fixed[4..8], endian),
            .fields_len = std.mem.readInt(u32, fixed[12..16], endian),
        };
    }
};

pub const Connection = struct {
    io: Io,
    stream: Io.net.Stream,
    deadline: Io.Timeout,
    serial: u32 = 0,
    /// Error name of the last call that returned `error.CallFailed` (for example
    /// `org.bluez.Error.InProgress`), or null when the last call succeeded. Points into the
    /// caller's reply buffer, which must stay alive while this is read.
    last_error: ?[]const u8 = null,

    /// Connect, authenticate and say Hello. Everything done on the connection, this included, must
    /// finish within `seconds`. `buf` is scratch space for the Hello reply.
    pub fn open(io: Io, path: []const u8, seconds: i64, buf: []u8) !Connection {
        return openUntil(io, path, .fromNow(io, .{ .raw = .fromSeconds(seconds), .clock = .awake }), buf);
    }

    /// Same as `open`, with one absolute deadline shared by every call on the connection.
    pub fn openUntil(io: Io, path: []const u8, deadline: Io.Clock.Timestamp, buf: []u8) !Connection {
        const address: Io.net.UnixAddress = try .init(path);
        var c: Connection = .{
            .io = io,
            .stream = try address.connect(io),
            .deadline = .{ .deadline = deadline },
        };
        errdefer c.close();
        try c.authenticate();
        _ = try c.call(.{
            .destination = "org.freedesktop.DBus",
            .path = "/org/freedesktop/DBus",
            .interface = "org.freedesktop.DBus",
            .member = "Hello",
        }, buf);
        return c;
    }

    pub fn close(c: *Connection) void {
        c.stream.close(c.io);
    }

    /// Give the calls still to come on this connection an absolute deadline, so one slow
    /// attempt inside a pass cannot push the whole connect past its budget.
    pub fn setDeadline(c: *Connection, deadline: Io.Clock.Timestamp) void {
        c.deadline = .{ .deadline = deadline };
    }

    fn send(c: *Connection, data: []const u8) !void {
        var w = c.stream.writer(c.io, &.{});
        w.interface.writeAll(data) catch return error.BusClosed;
    }

    fn receive(c: *Connection, into: []u8) !void {
        var done: usize = 0;
        while (done < into.len) {
            var data: [1][]u8 = .{into[done..]};
            const result = try c.io.operateTimeout(.{ .net_read = .{
                .socket_handle = c.stream.socket.handle,
                .data = &data,
            } }, c.deadline);
            const n = (try result.net_read).data_len;
            if (n == 0) return error.BusClosed;
            done += n;
        }
    }

    /// SASL EXTERNAL: the bus checks our user id against the socket's credentials.
    fn authenticate(c: *Connection) !void {
        var uid_text: [16]u8 = undefined;
        const uid = try std.fmt.bufPrint(&uid_text, "{d}", .{std.os.linux.getuid()});
        var line: [64]u8 = undefined;
        const auth = try std.fmt.bufPrint(&line, "\x00AUTH EXTERNAL {x}\r\n", .{uid});
        try c.send(auth);
        var answer: [256]u8 = undefined;
        var len: usize = 0;
        while (len == 0 or answer[len - 1] != '\n') : (len += 1) {
            if (len == answer.len) return error.BadMessage;
            try c.receive(answer[len..][0..1]);
        }
        if (!std.mem.startsWith(u8, answer[0..len], "OK ")) return error.AuthRejected;
        try c.send("BEGIN\r\n");
    }

    /// Make a call and wait for its reply, which lives in `buf`. An error reply is `error.CallFailed`,
    /// with its error name left in `last_error` (also in `buf`).
    pub fn call(c: *Connection, what: Call, buf: []u8) !Reply {
        c.serial += 1;
        c.last_error = null;
        var out: [512]u8 = undefined;
        try c.send(try encodeCall(&out, c.serial, what));
        while (true) {
            var fixed: [16]u8 = undefined;
            try c.receive(&fixed);
            const h: Header = try .parse(&fixed);
            const fields_end = std.mem.alignForward(u64, h.fields_len, 8);
            const total = fields_end + h.body_len;
            if (total > buf.len) return error.MessageTooLong;
            const rest = buf[0..@intCast(total)];
            try c.receive(rest);
            if (h.kind != method_return and h.kind != error_reply) continue;

            // The fields start at offset 16 of the message, so their alignment is unchanged here.
            var fields: Cursor = .{ .data = rest[0..h.fields_len], .endian = h.endian };
            var reply_to: ?u32 = null;
            var sig: []const u8 = "";
            var error_name: ?[]const u8 = null;
            while (fields.pos < fields.data.len) {
                try fields.alignTo(8);
                const code = try fields.byte();
                const value_type = try fields.signature();
                if (code == 5 and std.mem.eql(u8, value_type, "u")) {
                    reply_to = try fields.uint32();
                } else if (code == 8 and std.mem.eql(u8, value_type, "g")) {
                    sig = try fields.signature();
                } else if (code == 4 and std.mem.eql(u8, value_type, "s")) {
                    error_name = try fields.string();
                } else try fields.skip(value_type);
            }
            if (reply_to != c.serial) continue;
            if (h.kind == error_reply) {
                c.last_error = error_name;
                return error.CallFailed;
            }
            return .{ .body = rest[@intCast(fields_end)..], .signature = sig, .endian = h.endian };
        }
    }
};

test "a method call is marshalled as the specification says" {
    var buf: [256]u8 = undefined;
    const sent = try encodeCall(&buf, 7, .{ .destination = "d.e", .path = "/p", .interface = "i.f", .member = "M" });
    const expected = "l\x01\x00\x01" ++ "\x00\x00\x00\x00" ++ "\x07\x00\x00\x00" ++ "\x3c\x00\x00\x00" ++
        "\x01\x01o\x00" ++ "\x02\x00\x00\x00/p\x00" ++ "\x00\x00\x00\x00\x00" ++
        "\x02\x01s\x00" ++ "\x03\x00\x00\x00i.f\x00" ++ "\x00\x00\x00\x00" ++
        "\x03\x01s\x00" ++ "\x01\x00\x00\x00M\x00" ++ "\x00\x00\x00\x00\x00\x00" ++
        "\x06\x01s\x00" ++ "\x03\x00\x00\x00d.e\x00" ++ "\x00\x00\x00\x00";
    try std.testing.expectEqualSlices(u8, expected, sent);
}

test "a string argument is marshalled as the body" {
    var buf: [256]u8 = undefined;
    const sent = try encodeCall(&buf, 1, .{ .destination = "d.e", .path = "/p", .interface = "i.f", .member = "M", .arg = "xy" });
    const h: Header = try .parse(sent[0..16]);
    try std.testing.expectEqual(7, h.body_len);
    try std.testing.expectEqual(16 + std.mem.alignForward(u32, h.fields_len, 8) + h.body_len, sent.len);
    try std.testing.expectEqualSlices(u8, "\x02\x00\x00\x00xy\x00", sent[sent.len - 7 ..]);
}

test "truncated and nonsense values are refused, not read past" {
    var short: Cursor = .{ .data = "\x09\x00\x00\x00ab" };
    try std.testing.expectError(error.BadMessage, short.string());
    var long: Cursor = .{ .data = "\xff\xff\xff\xff" };
    try std.testing.expectError(error.BadMessage, long.skip("as"));
    var cut: Cursor = .{ .data = "\x01v\x00" };
    try std.testing.expectError(error.BadMessage, cut.skip("v"));
    var open: Cursor = .{ .data = "\x00\x00\x00\x00\x00\x00\x00\x00" };
    try std.testing.expectError(error.BadMessage, open.skip("(a"));
}
