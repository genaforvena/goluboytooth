//! Refuse device addresses, radio captures and bonding keys in this public repository:
//! `tools/leakcheck.sh --staged|--tracked [--repo PATH]`
//!
//! Exit 0: nothing found. Exit 2: found something. Exit 3: UNKNOWN (the files could not be read).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const ascii = std.ascii;

const placeholders = [_]*const [12]u8{ "000000000000", "AABBCCDDEEFF", "112233445566" };

fn isPunctuation(c: u8) bool {
    return c == ':' or c == '_' or c == '-';
}

fn isSeparator(c: u8) bool {
    return c == ' ' or isPunctuation(c);
}

fn isPlaceholder(text: []const u8) bool {
    var digits: [12]u8 = undefined;
    var n: usize = 0;
    for (text) |c| {
        if (!ascii.isHex(c)) continue;
        if (n == digits.len) return false;
        digits[n] = ascii.toUpper(c);
        n += 1;
    }
    for (placeholders) |p| if (std.mem.eql(u8, digits[0..n], p)) return true;
    return false;
}

/// Two hex digits at `i` that are not part of a longer word.
fn isPair(data: []const u8, i: usize, comptime isWord: fn (u8) bool) bool {
    if (i + 2 > data.len or !ascii.isHex(data[i]) or !ascii.isHex(data[i + 1])) return false;
    if (i > 0 and isWord(data[i - 1])) return false;
    return i + 2 == data.len or !isWord(data[i + 2]);
}

fn isExactPlaceholder(data: []const u8, start: usize, end: usize) bool {
    if (start > 0 and ascii.isAlphanumeric(data[start - 1])) return false;
    if (end < data.len and ascii.isAlphanumeric(data[end])) return false;
    return isPlaceholder(data[start..end]);
}

/// Is there a chain of pairs, joined by single separators, whose length `wanted` accepts?
fn hasChain(
    data: []const u8,
    comptime isWord: fn (u8) bool,
    comptime isSep: fn (u8) bool,
    comptime wanted: fn (usize) bool,
) bool {
    var i: usize = 0;
    while (i < data.len) {
        if (!isPair(data, i, isWord)) {
            i += 1;
            continue;
        }
        var end = i + 2;
        var count: usize = 1;
        while (end < data.len and isSep(data[end]) and isPair(data, end + 1, isWord)) {
            end += 3;
            count += 1;
        }
        if (wanted(count) and !isExactPlaceholder(data, i, end)) return true;
        i = end;
    }
    return false;
}

/// Joined by punctuation alone, six pairs or more: an address, or one with something glued on.
fn sixOrMore(n: usize) bool {
    return n >= 6;
}

/// With spaces allowed only exactly six count: a longer run is a hex dump.
fn exactlySix(n: usize) bool {
    return n == 6;
}

/// Twelve hex digits as one word. Digits and letters are both required: twelve digits alone are
/// usually a timestamp.
fn hasBare(data: []const u8) bool {
    var start: usize = 0;
    for (0..data.len + 1) |i| {
        if (i < data.len and ascii.isAlphanumeric(data[i])) continue;
        const word = data[start..i];
        start = i + 1;
        if (word.len != 12) continue;
        var digit = false;
        var letter = false;
        for (word) |c| {
            if (!ascii.isHex(c)) break;
            if (ascii.isDigit(c)) digit = true else letter = true;
        } else if (digit and letter and !isPlaceholder(word)) return true;
    }
    return false;
}

fn isUuid(text: *const [36]u8) bool {
    for (text, 0..) |c, i| {
        const dash = i == 8 or i == 13 or i == 18 or i == 23;
        if (if (dash) c != '-' else !ascii.isHex(c)) return false;
    }
    return true;
}

fn hasAddress(arena: Allocator, data: []const u8) Allocator.Error!bool {
    // UUIDs end in twelve hex digits; blank them first.
    const copy = try arena.dupe(u8, data);
    var i: usize = 0;
    while (i + 36 <= copy.len) {
        if (isUuid(copy[i..][0..36])) {
            @memset(copy[i..][0..36], '.');
            i += 36;
        } else i += 1;
    }
    return hasChain(copy, ascii.isHex, isPunctuation, sixOrMore) or
        hasChain(copy, ascii.isAlphanumeric, isSeparator, exactlySix) or
        hasBare(copy);
}

/// Sixteen bytes in hex, each optionally followed by one separator.
fn isKeyValue(text: []const u8) bool {
    var i: usize = 0;
    for (0..16) |n| {
        if (i + 2 > text.len or !ascii.isHex(text[i]) or !ascii.isHex(text[i + 1])) return false;
        i += 2;
        if (n < 15 and i < text.len and isSeparator(text[i])) i += 1;
    }
    return true;
}

fn hasKey(data: []const u8) bool {
    // "Key=" is how BlueZ writes it in its info file, under a [LinkKey] heading.
    const labels = [_][]const u8{ "linkkey", "link key", "longtermkey", "key" };
    for (0..data.len) |i| {
        for (labels) |label| {
            if (!ascii.startsWithIgnoreCase(data[i..], label)) continue;
            var j = i + label.len;
            if (std.mem.eql(u8, label, "key")) {
                // Require an "=" so prose like "key is ..." is not treated as a label.
                while (j < data.len and (data[j] == ' ' or data[j] == '\t')) j += 1;
                if (j == data.len or data[j] != '=') continue;
                j += 1;
            }
            for (0..5) |_| {
                if (isKeyValue(data[j..])) return true;
                if (j == data.len or ascii.isAlphanumeric(data[j]) or data[j] == '_') break;
                j += 1;
            }
        }
    }
    return false;
}

/// Write one line for each thing wrong with a file. Returns how many.
pub fn check(arena: Allocator, w: *Writer, name: []const u8, data: []const u8) (Allocator.Error || Writer.Error)!usize {
    var found: usize = 0;
    var shown = name;
    if (try hasAddress(arena, name)) {
        shown = "<file name withheld>"; // the report itself must not repeat the address
        try w.print("{s}: device address in file name\n", .{shown});
        found += 1;
    }
    const capture = for ([_][]const u8{ ".btsnoop", ".pcap", ".pcapng" }) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) break true;
    } else std.mem.startsWith(u8, data, "btsnoop\x00");
    const checks = [_]struct { bool, []const u8 }{
        .{ capture, "radio capture" },
        .{ try hasAddress(arena, data), "device address" },
        .{ hasKey(data), "bonding key" },
    };
    for (checks) |c| {
        if (!c[0]) continue;
        try w.print("{s}: {s}\n", .{ shown, c[1] });
        found += 1;
    }
    return found;
}

fn git(arena: Allocator, io: std.Io, repo: []const u8, args: []const []const u8) ![]const u8 {
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{ "git", "-C", repo }, args });
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(1 << 26),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    });
    if (!result.term.success()) return error.GitFailed;
    return result.stdout;
}

fn scan(arena: Allocator, io: std.Io, w: *Writer, repo: []const u8, staged: bool) !usize {
    const listing: []const []const u8 = if (staged)
        &.{ "diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR" }
    else
        &.{ "ls-files", "-z" };
    var names = std.mem.tokenizeScalar(u8, try git(arena, io, repo, listing), 0);
    var found: usize = 0;
    while (names.next()) |name| {
        const spec = try std.mem.concat(arena, u8, &.{ ":", name });
        found += try check(arena, w, name, try git(arena, io, repo, &.{ "show", spec }));
    }
    return found;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var file_writer: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const w = &file_writer.interface;
    defer w.flush() catch {};

    var staged: ?bool = null;
    var repo: []const u8 = ".";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--staged") and staged == null) {
            staged = true;
        } else if (std.mem.eql(u8, args[i], "--tracked") and staged == null) {
            staged = false;
        } else if (std.mem.eql(u8, args[i], "--repo") and i + 1 < args.len) {
            i += 1;
            repo = args[i];
        } else {
            staged = null;
            break;
        }
    }
    const mode = staged orelse {
        try w.writeAll("UNKNOWN: usage: leakcheck --staged|--tracked [--repo PATH]\n");
        return 3;
    };
    const found = scan(arena, init.io, w, repo, mode) catch |err| {
        try w.print("UNKNOWN: {t}\n", .{err});
        return 3;
    };
    try w.flush(); // a report that cannot be written must not exit as a result
    return if (found == 0) 0 else 2;
}

// Tests. Addresses and keys are assembled here so that this file passes the check itself.

const testing = std.testing;

const octets = [_]*const [2]u8{ "2C", "41", "5A", "12", "9F", "0B" };

inline fn joined(comptime sep: []const u8) *const [12 + 5 * sep.len]u8 {
    return octets[0] ++ sep ++ octets[1] ++ sep ++ octets[2] ++ sep ++ octets[3] ++ sep ++ octets[4] ++ sep ++ octets[5];
}

fn expectCheck(name: []const u8, data: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [512]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    _ = try check(arena.allocator(), &w, name, data);
    try testing.expectEqualStrings(expected, w.buffered());
}

const pairs: [15]*const [3]u8 = @splat("0f ");
const spaced_key = blk: {
    var text: []const u8 = "";
    for (pairs) |p| text = text ++ p;
    break :blk text ++ "0f";
};
const bare_key = blk: {
    var text: []const u8 = "";
    for (pairs) |p| text = text ++ p[0..2];
    break :blk text ++ "0f";
};

test "rejects address, capture and key" {
    try expectCheck("a.md", "speaker " ++ joined(":"), "a.md: device address\n");
    try expectCheck("a.py", "dev_" ++ joined("_"), "a.py: device address\n");
    try expectCheck("x.btsnoop", "", "x.btsnoop: radio capture\n");
    try expectCheck("x.bin", "btsnoop\x00\x00", "x.bin: radio capture\n");
    try expectCheck("a.txt", "Link key: " ++ bare_key, "a.txt: bonding key\n");
}

test "rejects spaced and BlueZ link keys" {
    try expectCheck("a.txt", "Link key: " ++ spaced_key, "a.txt: bonding key\n");
    try expectCheck("a.txt", "LinkKey " ++ spaced_key ++ "\n", "a.txt: bonding key\n");
    try expectCheck("info", "[LinkKey]\nKey=" ++ bare_key ++ "\nType=4\n", "info: bonding key\n");
    try expectCheck("a.txt", "key = " ++ bare_key ++ "\n", "a.txt: bonding key\n");
    try expectCheck("a.txt", "Key\t=\t" ++ spaced_key ++ "\n", "a.txt: bonding key\n");
}

test "accepts ordinary code and placeholders" {
    try expectCheck("a.py", "print('AA:BB:CC:DD:EE:FF', '12:34:56')\n", "");
    try expectCheck("a.txt", "key = \"value\"\nthe key is short\n", "");
}

test "rejects a placeholder with a letter glued on" {
    try expectCheck("a.txt", "x" ++ "00:00:00:00:00:00\n", "a.txt: device address\n");
    try expectCheck("a.txt", "00:00:00:00:00:00" ++ "x\n", "a.txt: device address\n");
}

test "rejects an address in a file name without repeating it" {
    inline for (.{ joined("_"), joined("") }) |name| {
        try expectCheck(name ++ ".txt", "", "<file name withheld>: device address in file name\n");
    }
}

test "rejects other spellings" {
    const o = octets;
    const mixed = o[0] ++ ":" ++ o[1] ++ "-" ++ o[2] ++ ":" ++ o[3] ++ "-" ++ o[4] ++ ":" ++ o[5];
    var lower: [12]u8 = undefined;
    const texts = [_][]const u8{
        joined(""),
        ascii.lowerString(&lower, joined("")),
        mixed,
        joined(" "),
        "port 22 " ++ joined(":"),
        "bose-" ++ joined(""),
        joined(":") ++ ":DE:F0", // eight pairs: too long for a plain address, still refused
    };
    for (texts) |text| {
        var buffer: [128]u8 = undefined;
        const line = try std.fmt.bufPrint(&buffer, "speaker {s} here", .{text});
        try expectCheck("a.md", line, "a.md: device address\n");
    }
}

test "accepts timestamps, UUIDs, hashes and hex dumps" {
    try expectCheck("a.py",
        \\2026-12-16 03:34:29 at 202612160334
        \\uuid 0000110b-0000-1000-8000-00805f9b34fb
        \\commit 84e030a and 575f5a5c0ffee0123456789abcdef0123456789a
        \\04 05 04 00 40 00 08
        \\
    , "");
}
