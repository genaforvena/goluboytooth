//! No-radio tests for `gbt rec` (row 8.2): fake endpoint streams in a temporary site file
//! exercise the WAV writer, Ctrl-C exit status and kill -9 playability.
const std = @import("std");

var built = false;
fn gbtBinary(arena: std.mem.Allocator) ![]const u8 {
    const io = std.testing.io;
    const path = ".zig-cache/tmp/gbt-test-rec-bin";
    if (!built) {
        std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tmp") catch {};
        const zig = if (std.process.Environ.getPosix(std.testing.environ, "GBT_ZIG")) |z| z else "zig";
        const emit = try std.fmt.allocPrint(arena, "-femit-bin={s}", .{path});
        const result = try std.process.run(arena, io, .{
            .argv = &.{
                zig,           "build-exe",                     "src/gbt.zig", "-O", "ReleaseSafe",
                "--cache-dir", ".zig-cache/gbt-test-rec-cache", emit,
            },
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 20),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
        });
        if (!result.term.success()) {
            std.debug.print("gbt build failed: {s}\n", .{result.stderr});
            return error.GbtBuildFailed;
        }
        built = true;
    }
    return try std.Io.Dir.cwd().realPathFileAlloc(io, path, arena);
}

fn readU32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn readU16(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

/// A WAV a player can open: canonical 44-byte header matching the data actually present.
/// `tolerate_tail` allows the one block a kill -9 can append before the header is rewritten.
fn checkWav(bytes: []const u8, tolerate_tail: usize) !void {
    try std.testing.expect(bytes.len >= 46);
    try std.testing.expectEqualStrings("RIFF", bytes[0..4]);
    try std.testing.expectEqualStrings("WAVE", bytes[8..12]);
    try std.testing.expectEqualStrings("fmt ", bytes[12..16]);
    try std.testing.expectEqual(@as(u32, 16), readU32(bytes, 16));
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, 20));
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, 22));
    try std.testing.expectEqual(@as(u32, 16000), readU32(bytes, 24));
    try std.testing.expectEqual(@as(u32, 32000), readU32(bytes, 28));
    try std.testing.expectEqual(@as(u16, 2), readU16(bytes, 32));
    try std.testing.expectEqual(@as(u16, 16), readU16(bytes, 34));
    try std.testing.expectEqualStrings("data", bytes[36..40]);
    const data_size: usize = readU32(bytes, 40);
    const riff_size: usize = readU32(bytes, 4);
    try std.testing.expectEqual(@as(usize, 36) + data_size, riff_size);
    try std.testing.expect(data_size >= 2);
    try std.testing.expect(bytes.len >= 44 + data_size);
    try std.testing.expect(bytes.len - 44 - data_size <= tolerate_tail);
    var nonzero = false;
    for (bytes[44 .. 44 + data_size]) |b| {
        if (b != 0) {
            nonzero = true;
            break;
        }
    }
    try std.testing.expect(nonzero);
}

const RunResult = struct {
    code: u8,
    out: []const u8,
    err: []const u8,
};

fn runShell(arena: std.mem.Allocator, root: []const u8, script: []const u8, env: *std.process.Environ.Map) !RunResult {
    const io = std.testing.io;
    const result = try std.process.run(arena, io, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .cwd = .{ .path = root },
        .environ_map = env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
    });
    return .{
        .code = switch (result.term) {
            .exited => |c| c,
            else => 255,
        },
        .out = result.stdout,
        .err = result.stderr,
    };
}

test "gbt rec records named endpoints until Ctrl-C and names unknown, absent and silent ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const exe = try gbtBinary(arena);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [4096]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    // 4096 bytes of non-zero s16le mono 16 kHz audio.
    var pcm: [4096]u8 = undefined;
    for (0..pcm.len) |i| pcm[i] = if (i % 2 == 0) 0x34 else 0x12;
    try tmp.dir.writeFile(io, .{ .sub_path = "good.dat", .data = &pcm });
    try tmp.dir.createDirPath(io, "capture.d");

    const devices = try std.fmt.allocPrint(arena,
        \\{{"endpoints":{{
        \\"good":{{"source":"pipe","path":"{s}/good.in"}},
        \\"loud":{{"source":"capture"}},
        \\"absent":{{"source":"pipe","path":"{s}/missing.in"}},
        \\"silent":{{"source":"pipe","path":"{s}/silent.in"}}
        \\}}}}
        \\
    , .{ root, root, root });
    try tmp.dir.writeFile(io, .{ .sub_path = "devices.json", .data = devices });

    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("TMPDIR", root);
    try env.put("GBT_DEVICES", try std.fmt.allocPrint(arena, "{s}/devices.json", .{root}));
    try env.put("GBT_CAPTURE_DIR", try std.fmt.allocPrint(arena, "{s}/capture.d", .{root}));

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\mkfifo good.in silent.in || exit 90
        \\( cat good.dat; sleep 5 ) > good.in & gw=$!
        \\( sleep 5 ) > silent.in & sw=$!
        \\( i=0; while [ ! -p capture.d/loud.fifo ] && [ "$i" -lt 200 ]; do sleep 0.02; i=$((i+1)); done
        \\  exec 3>capture.d/loud.fifo; cat good.dat >&3; sleep 5 ) & cw=$!
        \\"{s}" rec good loud absent silent nosuch > out 2> err & gp=$!
        \\sleep 1.5
        \\kill -INT "$gp"
        \\wait "$gp"; rc=$?
        \\kill "$gw" "$sw" "$cw" 2>/dev/null
        \\printf 'rc=%s\n' "$rc" > flags
        \\exit 0
    , .{exe});
    const r = try runShell(arena, root, script, &env);
    try std.testing.expectEqualStrings("", r.out);
    const flags = try tmp.dir.readFileAlloc(io, "flags", arena, .limited(1024));
    try std.testing.expect(std.mem.indexOf(u8, flags, "rc=1") != null);
    const gbt_err = try tmp.dir.readFileAlloc(io, "err", arena, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, gbt_err, "absent: absent") != null);
    try std.testing.expect(std.mem.indexOf(u8, gbt_err, "silent: silent") != null);
    try std.testing.expect(std.mem.indexOf(u8, gbt_err, "nosuch: unknown endpoint") != null);
    try std.testing.expect(std.mem.indexOf(u8, gbt_err, "good:") == null);
    try std.testing.expect(std.mem.indexOf(u8, gbt_err, "loud:") == null);

    const good_wav = try tmp.dir.readFileAlloc(io, "good.wav", arena, .limited(1 << 20));
    try checkWav(good_wav, 0);
    try std.testing.expectEqual(@as(usize, 44 + 4096), good_wav.len);
    const loud_wav = try tmp.dir.readFileAlloc(io, "loud.wav", arena, .limited(1 << 20));
    try checkWav(loud_wav, 0);
    try std.testing.expectEqual(@as(usize, 44 + 4096), loud_wav.len);
    // The capture subscriber FIFO is removed on a clean stop.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "capture.d/loud.fifo", .{}));
    // No file is left behind for the failed names; a silent source leaves an empty WAV.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "absent.wav", .{}));
    const silent_wav = try tmp.dir.readFileAlloc(io, "silent.wav", arena, .limited(1024));
    try std.testing.expectEqual(@as(usize, 44), silent_wav.len);
    try std.testing.expectEqual(@as(u32, 0), readU32(silent_wav, 40));
}

test "gbt rec WAVs stay playable after kill -9" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const exe = try gbtBinary(arena);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [4096]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    // A continuous non-zero stream the writer keeps feeding while the recorder runs.
    var pcm: [4096]u8 = undefined;
    for (0..pcm.len) |i| pcm[i] = if (i % 2 == 0) 0x01 else 0x40;
    try tmp.dir.writeFile(io, .{ .sub_path = "good.dat", .data = &pcm });
    const devices = try std.fmt.allocPrint(arena,
        \\{{"endpoints":{{"good":{{"source":"pipe","path":"{s}/good.in"}}}}}}
        \\
    , .{root});
    try tmp.dir.writeFile(io, .{ .sub_path = "devices.json", .data = devices });

    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("TMPDIR", root);
    try env.put("GBT_DEVICES", try std.fmt.allocPrint(arena, "{s}/devices.json", .{root}));
    try env.put("GBT_CAPTURE_DIR", try std.fmt.allocPrint(arena, "{s}/capture.d", .{root}));

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\mkfifo good.in || exit 90
        \\( while :; do cat good.dat; done ) > good.in & gw=$!
        \\"{s}" rec good > out 2> err & gp=$!
        \\i=0
        \\while [ "$(wc -c < good.wav 2>/dev/null || echo 0)" -le 8192 ] && [ "$i" -lt 100 ]; do
        \\  sleep 0.05; i=$((i+1))
        \\done
        \\kill -9 "$gp" 2>/dev/null
        \\wait "$gp" 2>/dev/null
        \\kill "$gw" 2>/dev/null
        \\rm -f good.in
        \\exit 0
    , .{exe});
    _ = try runShell(arena, root, script, &env);

    const wav = try tmp.dir.readFileAlloc(io, "good.wav", arena, .limited(1 << 22));
    // Header lag is at most one buffered block; the file must still be a valid WAV with audio.
    try checkWav(wav, 4096);
    try std.testing.expect(wav.len > 44 + 8192);
}

test "gbt rec idles after a pipe writer closes and still exits 0 on Ctrl-C" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const exe = try gbtBinary(arena);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [4096]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    var pcm: [4096]u8 = undefined;
    for (0..pcm.len) |i| pcm[i] = if (i % 2 == 0) 0x34 else 0x12;
    try tmp.dir.writeFile(io, .{ .sub_path = "good.dat", .data = &pcm });
    const devices = try std.fmt.allocPrint(arena,
        \\{{"endpoints":{{"good":{{"source":"pipe","path":"{s}/good.in"}}}}}}
        \\
    , .{root});
    try tmp.dir.writeFile(io, .{ .sub_path = "devices.json", .data = devices });

    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("TMPDIR", root);
    try env.put("GBT_DEVICES", try std.fmt.allocPrint(arena, "{s}/devices.json", .{root}));
    try env.put("GBT_CAPTURE_DIR", try std.fmt.allocPrint(arena, "{s}/capture.d", .{root}));

    // Write one block, close the writer (FIFO now always reports POLLHUP), keep gbt idle
    // for a second and compare its CPU time; then Ctrl-C must still stop it cleanly.
    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\mkfifo good.in || exit 90
        \\"{s}" rec good > out 2> err & gp=$!
        \\exec 3>good.in
        \\cat good.dat >&3
        \\exec 3>&-
        \\i=0
        \\while [ "$(wc -c < good.wav 2>/dev/null || echo 0)" -lt 4140 ] && [ "$i" -lt 100 ]; do
        \\  sleep 0.02; i=$((i+1))
        \\done
        \\t0=$(awk '{{print $14+$15}}' /proc/$gp/stat)
        \\sleep 1
        \\t1=$(awk '{{print $14+$15}}' /proc/$gp/stat)
        \\printf 'ticks=%s\n' "$((t1-t0))" > cpu
        \\kill -INT "$gp"
        \\wait "$gp"; rc=$?
        \\printf 'rc=%s\n' "$rc" > flags
        \\exit 0
    , .{exe});
    _ = try runShell(arena, root, script, &env);

    const flags = try tmp.dir.readFileAlloc(io, "flags", arena, .limited(1024));
    try std.testing.expect(std.mem.indexOf(u8, flags, "rc=0") != null);
    const cpu = try tmp.dir.readFileAlloc(io, "cpu", arena, .limited(1024));
    try std.testing.expect(std.mem.startsWith(u8, cpu, "ticks="));
    const ticks = try std.fmt.parseInt(u32, std.mem.trim(u8, cpu["ticks=".len..], " \n"), 10);
    // Idle: ~50 polls/s costs well under 20 ticks (0.2 CPU-s) in one second;
    // the bug burned the whole core (~100 ticks).
    try std.testing.expect(ticks < 20);

    const wav = try tmp.dir.readFileAlloc(io, "good.wav", arena, .limited(1 << 20));
    try checkWav(wav, 0);
    try std.testing.expectEqual(@as(usize, 44 + 4096), wav.len);
    const gbt_err = try tmp.dir.readFileAlloc(io, "err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", gbt_err);
}
