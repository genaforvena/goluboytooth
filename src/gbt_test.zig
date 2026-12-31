//! No-radio tests for `gbt rec` (rows 8.2 and 8.3): fake endpoint streams in a temporary site
//! file exercise the WAV writer, Ctrl-C exit status and kill -9 playability; a fake SSH and
//! fake Mac recorder exercise the Mac mic endpoint and its crash-only lifecycle.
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

test "gbt rec records a duplicated endpoint name once with one valid WAV" {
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
    try tmp.dir.createDirPath(io, "capture.d");

    const devices = try std.fmt.allocPrint(arena,
        \\{{"endpoints":{{
        \\"bose":{{"source":"capture"}},
        \\"mac":{{"source":"pipe","path":"{s}/mac.fifo"}}
        \\}}}}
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
        \\mkfifo mac.fifo || exit 90
        \\( cat good.dat > mac.fifo; sleep 5 ) & mw=$!
        \\( i=0; while [ ! -p capture.d/bose.fifo ] && [ "$i" -lt 200 ]; do sleep 0.02; i=$((i+1)); done
        \\  exec 3>capture.d/bose.fifo; cat good.dat >&3; sleep 5 ) & bw=$!
        \\"{s}" rec bose bose mac mac > out 2> err & gp=$!
        \\sleep 1.5
        \\kill -INT "$gp"
        \\wait "$gp"; rc=$?
        \\kill "$mw" "$bw" 2>/dev/null
        \\printf 'rc=%s\n' "$rc" > flags
        \\exit 0
    , .{exe});
    const r = try runShell(arena, root, script, &env);
    try std.testing.expectEqualStrings("", r.out);
    const flags = try tmp.dir.readFileAlloc(io, "flags", arena, .limited(1024));
    try std.testing.expect(std.mem.indexOf(u8, flags, "rc=0") != null);
    const gbt_err = try tmp.dir.readFileAlloc(io, "err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", gbt_err);

    const bose_wav = try tmp.dir.readFileAlloc(io, "bose.wav", arena, .limited(1 << 20));
    try checkWav(bose_wav, 0);
    try std.testing.expectEqual(@as(usize, 44 + 4096), bose_wav.len);
    const mac_wav = try tmp.dir.readFileAlloc(io, "mac.wav", arena, .limited(1 << 20));
    try checkWav(mac_wav, 0);
    try std.testing.expectEqual(@as(usize, 44 + 4096), mac_wav.len);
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

const fake_ssh =
    \\#!/bin/sh
    \\printf '%s\n' "$$" > "$FAKE_SSH_PID"
    \\if [ -n "${FAKE_REMOTE_CWD:-}" ]; then cd "$FAKE_REMOTE_CWD" || exit 1; fi
    \\for last do :; done
    \\exec sh -c "$last"
;
const fake_recorder =
    \\#!/bin/sh
    \\parent=$PPID
    \\printf '%s\n' "$$" > "$FAKE_REC_PID"
    \\trap 'printf closed > "$FAKE_REC_CLOSED"; exit 0' EXIT
    \\trap 'exit 0' INT TERM HUP
    \\while :; do
    \\  now=$(awk '/^PPid:/ {print $2}' /proc/$$/status)
    \\  [ "$now" = "$parent" ] || exit 0
    \\  cat "$FAKE_PCM" || exit 0
    \\  sleep 0.02 || exit 0
    \\done
;

const MacHarness = struct {
    root: []const u8,
    exe: []const u8,
    mac_gbt: []const u8,
    env: std.process.Environ.Map,
};

/// A temporary site file with `mac` as a pipe endpoint, fake `ssh` and fake `mac-recorder`.
fn setupMacHarness(arena: std.mem.Allocator, tmp: *std.testing.TmpDir) !MacHarness {
    const io = std.testing.io;
    const exe = try gbtBinary(arena);
    const mac_gbt = try std.Io.Dir.cwd().realPathFileAlloc(io, "packaging/gbt", arena);
    var root_buf: [4096]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = try arena.dupe(u8, root_buf[0..root_len]);

    var pcm: [4096]u8 = undefined;
    for (0..pcm.len) |i| pcm[i] = if (i % 2 == 0) 0x34 else 0x12;
    try tmp.dir.writeFile(io, .{ .sub_path = "pcm.dat", .data = &pcm });
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/ssh", .data = fake_ssh });
    const remote_gbt = try std.fmt.allocPrint(arena, "#!/bin/sh\nexec \"{s}\" \"$@\"\n", .{exe});
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/gbt", .data = remote_gbt });
    try tmp.dir.writeFile(io, .{ .sub_path = "fakerec", .data = fake_recorder });
    const devices = try std.fmt.allocPrint(arena,
        \\{{"endpoints":{{
        \\"bose":{{"source":"pipe","path":"{s}/bose.in"}},
        \\"mac":{{"source":"pipe","path":"{s}/mac.fifo"}}
        \\}}}}
        \\
    , .{ root, root });
    try tmp.dir.writeFile(io, .{ .sub_path = "devices.json", .data = devices });

    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", try std.fmt.allocPrint(arena, "{s}/bin:/usr/bin:/bin", .{root}));
    try env.put("TMPDIR", root);
    try env.put("GBT_DEVICES", try std.fmt.allocPrint(arena, "{s}/devices.json", .{root}));
    try env.put("GBT_CAPTURE_DIR", try std.fmt.allocPrint(arena, "{s}/capture.d", .{root}));
    try env.put("GBT_HUB", "fakehub");
    try env.put("GBT_MAC_FIFO", try std.fmt.allocPrint(arena, "{s}/mac.fifo", .{root}));
    try env.put("GBT_RECORDER", try std.fmt.allocPrint(arena, "{s}/fakerec", .{root}));
    try env.put("FAKE_PCM", try std.fmt.allocPrint(arena, "{s}/pcm.dat", .{root}));
    try env.put("FAKE_REC_PID", try std.fmt.allocPrint(arena, "{s}/rec.pid", .{root}));
    try env.put("FAKE_REC_CLOSED", try std.fmt.allocPrint(arena, "{s}/rec.closed", .{root}));
    try env.put("FAKE_SSH_PID", try std.fmt.allocPrint(arena, "{s}/ssh.pid", .{root}));
    const chmod = try runShell(arena, root, "chmod +x bin/ssh bin/gbt fakerec", &env);
    if (chmod.code != 0) return error.ChmodFailed;
    return .{ .root = root, .exe = exe, .mac_gbt = mac_gbt, .env = env };
}

fn readResult(arena: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    return try tmp.dir.readFileAlloc(std.testing.io, "result", arena, .limited(4096));
}

test "gbt rec mac sends the Mac mic over fake SSH into the hub mac endpoint and stops on Ctrl-C" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try setupMacHarness(arena, &tmp);

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\mkfifo mac.fifo || exit 90
        \\"{s}" rec mac > hub.out 2> hub.err &
        \\hpid=$!
        \\sleep 0.2
        \\env --default-signal=INT "{s}" rec mac > mac.out 2> mac.err &
        \\mpid=$!
        \\i=0
        \\while [ "$(wc -c < mac.wav 2>/dev/null || echo 0)" -lt 8192 ] && [ "$i" -lt 200 ]; do
        \\  sleep 0.05; i=$((i+1))
        \\done
        \\size_before=$(wc -c < mac.wav 2>/dev/null || echo 0)
        \\kill -INT "$mpid"
        \\wait "$mpid"; mrc=$?
        \\sleep 0.2
        \\rpid=$(cat rec.pid 2>/dev/null)
        \\if [ -n "$rpid" ] && kill -0 "$rpid" 2>/dev/null; then
        \\  st=; [ -r "/proc/$rpid/stat" ] && read -r _ _ st _ < "/proc/$rpid/stat" 2>/dev/null
        \\  if [ "$st" = Z ]; then rec_alive=no; else rec_alive=yes; fi
        \\else rec_alive=no; fi
        \\closed=$(cat rec.closed 2>/dev/null || echo NO)
        \\kill -INT "$hpid"
        \\wait "$hpid"; hrc=$?
        \\printf 'size=%s mrc=%s hrc=%s rec_alive=%s closed=%s\n' \
        \\  "$size_before" "$mrc" "$hrc" "$rec_alive" "$closed" > result
        \\exit 0
    , .{ h.exe, h.mac_gbt });
    const r = try runShell(arena, h.root, script, &h.env);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const result = try readResult(arena, &tmp);
    try std.testing.expect(std.mem.indexOf(u8, result, "mrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "hrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "rec_alive=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "closed=closed") != null);
    const size_txt = std.mem.sliceTo(result, ' ');
    const before = try std.fmt.parseInt(usize, size_txt["size=".len..], 10);
    try std.testing.expect(before >= 8192);

    const wav = try tmp.dir.readFileAlloc(io, "mac.wav", arena, .limited(1 << 22));
    try checkWav(wav, 0);
    const hub_err = try tmp.dir.readFileAlloc(io, "hub.err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", hub_err);
    const mac_err = try tmp.dir.readFileAlloc(io, "mac.err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", mac_err);
}

test "gbt rec mac stops the recorder when the SSH connection dies" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try setupMacHarness(arena, &tmp);

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\mkfifo mac.fifo || exit 90
        \\"{s}" rec mac > hub.out 2> hub.err &
        \\hpid=$!
        \\sleep 0.2
        \\env --default-signal=INT "{s}" rec mac > mac.out 2> mac.err &
        \\mpid=$!
        \\i=0
        \\while [ "$(wc -c < mac.wav 2>/dev/null || echo 0)" -lt 8192 ] && [ "$i" -lt 200 ]; do
        \\  sleep 0.05; i=$((i+1))
        \\done
        \\kill -9 "$(cat ssh.pid)"
        \\wait "$mpid"; mrc=$?
        \\sleep 0.2
        \\rpid=$(cat rec.pid 2>/dev/null)
        \\if [ -n "$rpid" ] && kill -0 "$rpid" 2>/dev/null; then
        \\  st=; [ -r "/proc/$rpid/stat" ] && read -r _ _ st _ < "/proc/$rpid/stat" 2>/dev/null
        \\  if [ "$st" = Z ]; then rec_alive=no; else rec_alive=yes; fi
        \\else rec_alive=no; fi
        \\closed=$(cat rec.closed 2>/dev/null || echo NO)
        \\if kill -0 "$hpid" 2>/dev/null; then hub_alive=yes; else hub_alive=no; fi
        \\kill -INT "$hpid"
        \\wait "$hpid"; hrc=$?
        \\printf 'mrc=%s hrc=%s rec_alive=%s closed=%s hub_alive=%s\n' \
        \\  "$mrc" "$hrc" "$rec_alive" "$closed" "$hub_alive" > result
        \\exit 0
    , .{ h.exe, h.mac_gbt });
    const r = try runShell(arena, h.root, script, &h.env);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const result = try readResult(arena, &tmp);
    try std.testing.expect(std.mem.indexOf(u8, result, "mrc=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "hrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "rec_alive=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "closed=closed") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "hub_alive=yes") != null);

    const wav = try tmp.dir.readFileAlloc(io, "mac.wav", arena, .limited(1 << 22));
    try checkWav(wav, 0);
    const hub_err = try tmp.dir.readFileAlloc(io, "hub.err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", hub_err);
}

test "gbt rec mac stops the recorder when the hub reader dies" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try setupMacHarness(arena, &tmp);

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\mkfifo mac.fifo || exit 90
        \\"{s}" rec mac > hub.out 2> hub.err &
        \\hpid=$!
        \\sleep 0.2
        \\env --default-signal=INT "{s}" rec mac > mac.out 2> mac.err &
        \\mpid=$!
        \\i=0
        \\while [ "$(wc -c < mac.wav 2>/dev/null || echo 0)" -lt 8192 ] && [ "$i" -lt 200 ]; do
        \\  sleep 0.05; i=$((i+1))
        \\done
        \\kill -INT "$hpid"
        \\wait "$hpid"; hrc=$?
        \\wait "$mpid"; mrc=$?
        \\sleep 0.2
        \\rpid=$(cat rec.pid 2>/dev/null)
        \\if [ -n "$rpid" ] && kill -0 "$rpid" 2>/dev/null; then
        \\  st=; [ -r "/proc/$rpid/stat" ] && read -r _ _ st _ < "/proc/$rpid/stat" 2>/dev/null
        \\  if [ "$st" = Z ]; then rec_alive=no; else rec_alive=yes; fi
        \\else rec_alive=no; fi
        \\closed=$(cat rec.closed 2>/dev/null || echo NO)
        \\printf 'mrc=%s hrc=%s rec_alive=%s closed=%s\n' "$mrc" "$hrc" "$rec_alive" "$closed" > result
        \\exit 0
    , .{ h.exe, h.mac_gbt });
    const r = try runShell(arena, h.root, script, &h.env);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const result = try readResult(arena, &tmp);
    try std.testing.expect(std.mem.indexOf(u8, result, "mrc=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "hrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "rec_alive=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "closed=closed") != null);

    const wav = try tmp.dir.readFileAlloc(io, "mac.wav", arena, .limited(1 << 22));
    try checkWav(wav, 0);
    const hub_err = try tmp.dir.readFileAlloc(io, "hub.err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", hub_err);
}

test "gbt rec mac ends the hub stream when the recorder dies" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try setupMacHarness(arena, &tmp);

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\mkfifo mac.fifo || exit 90
        \\"{s}" rec mac > hub.out 2> hub.err &
        \\hpid=$!
        \\sleep 0.2
        \\env --default-signal=INT "{s}" rec mac > mac.out 2> mac.err &
        \\mpid=$!
        \\i=0
        \\while [ "$(wc -c < mac.wav 2>/dev/null || echo 0)" -lt 8192 ] && [ "$i" -lt 200 ]; do
        \\  sleep 0.05; i=$((i+1))
        \\done
        \\kill -TERM "$(cat rec.pid)"
        \\wait "$mpid"; mrc=$?
        \\sleep 0.2
        \\if kill -0 "$hpid" 2>/dev/null; then hub_alive=yes; else hub_alive=no; fi
        \\closed=$(cat rec.closed 2>/dev/null || echo NO)
        \\kill -INT "$hpid"
        \\wait "$hpid"; hrc=$?
        \\printf 'mrc=%s hrc=%s hub_alive=%s closed=%s\n' "$mrc" "$hrc" "$hub_alive" "$closed" > result
        \\exit 0
    , .{ h.exe, h.mac_gbt });
    const r = try runShell(arena, h.root, script, &h.env);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const result = try readResult(arena, &tmp);
    try std.testing.expect(std.mem.indexOf(u8, result, "mrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "hrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "hub_alive=yes") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "closed=closed") != null);

    const wav = try tmp.dir.readFileAlloc(io, "mac.wav", arena, .limited(1 << 22));
    try checkWav(wav, 0);
}

test "gbt rec mac stops the recorder when the Mac client is killed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try setupMacHarness(arena, &tmp);

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\mkfifo mac.fifo || exit 90
        \\"{s}" rec mac > hub.out 2> hub.err &
        \\hpid=$!
        \\sleep 0.2
        \\env --default-signal=INT "{s}" rec mac > mac.out 2> mac.err &
        \\mpid=$!
        \\i=0
        \\while [ "$(wc -c < mac.wav 2>/dev/null || echo 0)" -lt 8192 ] && [ "$i" -lt 200 ]; do
        \\  sleep 0.05; i=$((i+1))
        \\done
        \\kill -9 "$mpid"
        \\wait "$mpid"; mrc=$?
        \\i=0
        \\while [ ! -f rec.closed ] && [ "$i" -lt 100 ]; do
        \\  sleep 0.02; i=$((i+1))
        \\done
        \\sleep 0.2
        \\rpid=$(cat rec.pid 2>/dev/null)
        \\if [ -n "$rpid" ] && kill -0 "$rpid" 2>/dev/null; then
        \\  st=; [ -r "/proc/$rpid/stat" ] && read -r _ _ st _ < "/proc/$rpid/stat" 2>/dev/null
        \\  if [ "$st" = Z ]; then rec_alive=no; else rec_alive=yes; fi
        \\else rec_alive=no; fi
        \\closed=$(cat rec.closed 2>/dev/null || echo NO)
        \\if kill -0 "$hpid" 2>/dev/null; then hub_alive=yes; else hub_alive=no; fi
        \\kill -INT "$hpid"
        \\wait "$hpid"; hrc=$?
        \\printf 'mrc=%s hrc=%s rec_alive=%s closed=%s hub_alive=%s\n' \
        \\  "$mrc" "$hrc" "$rec_alive" "$closed" "$hub_alive" > result
        \\exit 0
    , .{ h.exe, h.mac_gbt });
    const r = try runShell(arena, h.root, script, &h.env);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const result = try readResult(arena, &tmp);
    try std.testing.expect(std.mem.indexOf(u8, result, "hrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "rec_alive=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "closed=closed") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "hub_alive=yes") != null);

    const wav = try tmp.dir.readFileAlloc(io, "mac.wav", arena, .limited(1 << 22));
    try checkWav(wav, 0);
    const hub_err = try tmp.dir.readFileAlloc(io, "hub.err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", hub_err);
}

test "gbt rec mac waits for a hub reader before opening the mic" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try setupMacHarness(arena, &tmp);

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\env --default-signal=INT "{s}" rec mac > mac.out 2> mac.err &
        \\mpid=$!
        \\sleep 0.5
        \\if [ -f rec.pid ]; then early=yes; else early=no; fi
        \\if [ -f mac.wav ]; then wav_early=yes; else wav_early=no; fi
        \\"{s}" rec mac > hub.out 2> hub.err &
        \\hpid=$!
        \\i=0
        \\while [ "$(wc -c < mac.wav 2>/dev/null || echo 0)" -lt 8192 ] && [ "$i" -lt 200 ]; do
        \\  sleep 0.05; i=$((i+1))
        \\done
        \\kill -INT "$mpid"
        \\wait "$mpid"; mrc=$?
        \\sleep 0.2
        \\rpid=$(cat rec.pid 2>/dev/null)
        \\if [ -n "$rpid" ] && kill -0 "$rpid" 2>/dev/null; then
        \\  st=; [ -r "/proc/$rpid/stat" ] && read -r _ _ st _ < "/proc/$rpid/stat" 2>/dev/null
        \\  if [ "$st" = Z ]; then rec_alive=no; else rec_alive=yes; fi
        \\else rec_alive=no; fi
        \\closed=$(cat rec.closed 2>/dev/null || echo NO)
        \\kill -INT "$hpid"
        \\wait "$hpid"; hrc=$?
        \\printf 'early=%s wav_early=%s mrc=%s hrc=%s rec_alive=%s closed=%s\n' \
        \\  "$early" "$wav_early" "$mrc" "$hrc" "$rec_alive" "$closed" > result
        \\exit 0
    , .{ h.mac_gbt, h.exe });
    const r = try runShell(arena, h.root, script, &h.env);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const result = try readResult(arena, &tmp);
    try std.testing.expect(std.mem.indexOf(u8, result, "early=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "wav_early=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "mrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "hrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "rec_alive=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "closed=closed") != null);

    const wav = try tmp.dir.readFileAlloc(io, "mac.wav", arena, .limited(1 << 22));
    try checkWav(wav, 0);
    const hub_err = try tmp.dir.readFileAlloc(io, "hub.err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", hub_err);
    const mac_err = try tmp.dir.readFileAlloc(io, "mac.err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", mac_err);
}

test "gbt rec mac exits cleanly on Ctrl-C while waiting for a hub reader" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try setupMacHarness(arena, &tmp);

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\env --default-signal=INT "{s}" rec mac > mac.out 2> mac.err &
        \\mpid=$!
        \\sleep 0.3
        \\kill -INT "$mpid"
        \\wait "$mpid"; mrc=$?
        \\if [ -f rec.pid ]; then opened=yes; else opened=no; fi
        \\if [ -f mac.wav ]; then wav=yes; else wav=no; fi
        \\printf 'mrc=%s opened=%s wav=%s\n' "$mrc" "$opened" "$wav" > result
        \\exit 0
    , .{h.mac_gbt});
    const r = try runShell(arena, h.root, script, &h.env);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const result = try readResult(arena, &tmp);
    try std.testing.expect(std.mem.indexOf(u8, result, "mrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "opened=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "wav=no") != null);
    const mac_err = try tmp.dir.readFileAlloc(io, "mac.err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", mac_err);
}

const stubborn_ssh =
    \\#!/bin/sh
    \\printf '%s\n' "$$" > "$FAKE_SSH_PID"
    \\trap '' INT TERM HUP
    \\for last do :; done
    \\exec sh -c "$last"
;
const stubborn_recorder =
    \\#!/bin/sh
    \\printf '%s\n' "$$" > "$FAKE_REC_PID"
    \\trap '' INT TERM HUP
    \\while :; do
    \\  cat "$FAKE_PCM" || exit 0
    \\  sleep 0.02 || exit 0
    \\done
;
const stubborn_wait_ssh =
    \\#!/bin/sh
    \\printf '%s\n' "$$" > "$FAKE_SSH_PID"
    \\trap '' INT TERM HUP
    \\sleep 30
;

test "gbt rec mac kills a recorder and ssh that ignore TERM" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try setupMacHarness(arena, &tmp);
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/ssh", .data = stubborn_ssh });
    try tmp.dir.writeFile(io, .{ .sub_path = "fakerec", .data = stubborn_recorder });
    const chmod = try runShell(arena, h.root, "chmod +x bin/ssh fakerec", &h.env);
    if (chmod.code != 0) return error.ChmodFailed;

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\mkfifo mac.fifo || exit 90
        \\"{s}" rec mac > hub.out 2> hub.err &
        \\hpid=$!
        \\sleep 0.2
        \\env --default-signal=INT "{s}" rec mac > mac.out 2> mac.err &
        \\mpid=$!
        \\i=0
        \\while [ "$(wc -c < mac.wav 2>/dev/null || echo 0)" -lt 8192 ] && [ "$i" -lt 200 ]; do
        \\  sleep 0.05; i=$((i+1))
        \\done
        \\t0=$(date +%s)
        \\kill -INT "$mpid"
        \\wait "$mpid"; mrc=$?
        \\t1=$(date +%s)
        \\elapsed=$((t1-t0))
        \\for p in "$(cat ssh.pid 2>/dev/null)" "$(cat rec.pid 2>/dev/null)"; do
        \\  if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
        \\    printf 'alive=%s\n' "$p" >> alive
        \\  fi
        \\done
        \\kill -INT "$hpid"
        \\wait "$hpid"; hrc=$?
        \\printf 'mrc=%s hrc=%s elapsed=%s\n' "$mrc" "$hrc" "$elapsed" > result
        \\exit 0
    , .{ h.exe, h.mac_gbt });
    const r = try runShell(arena, h.root, script, &h.env);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const result = try readResult(arena, &tmp);
    try std.testing.expect(std.mem.indexOf(u8, result, "mrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "hrc=0") != null);
    const elapsed_txt = std.mem.sliceTo(result[std.mem.indexOf(u8, result, "elapsed=").? + "elapsed=".len ..], ' ');
    const elapsed = try std.fmt.parseInt(u32, std.mem.trim(u8, elapsed_txt, " \n"), 10);
    try std.testing.expect(elapsed <= 5);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "alive", .{}));

    const wav = try tmp.dir.readFileAlloc(io, "mac.wav", arena, .limited(1 << 22));
    try checkWav(wav, 0);
}

test "gbt rec mac exits when ssh ignores TERM while waiting for a hub reader" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try setupMacHarness(arena, &tmp);
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/ssh", .data = stubborn_wait_ssh });
    const chmod = try runShell(arena, h.root, "chmod +x bin/ssh", &h.env);
    if (chmod.code != 0) return error.ChmodFailed;

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\env --default-signal=INT "{s}" rec mac > mac.out 2> mac.err &
        \\mpid=$!
        \\i=0
        \\while [ ! -f ssh.pid ] && [ "$i" -lt 100 ]; do
        \\  sleep 0.02; i=$((i+1))
        \\done
        \\t0=$(date +%s)
        \\kill -INT "$mpid"
        \\wait "$mpid"; mrc=$?
        \\t1=$(date +%s)
        \\elapsed=$((t1-t0))
        \\spid=$(cat ssh.pid 2>/dev/null)
        \\if [ -n "$spid" ] && kill -0 "$spid" 2>/dev/null; then ssh_alive=yes; else ssh_alive=no; fi
        \\printf 'mrc=%s elapsed=%s ssh_alive=%s\n' "$mrc" "$elapsed" "$ssh_alive" > result
        \\exit 0
    , .{h.mac_gbt});
    const r = try runShell(arena, h.root, script, &h.env);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const result = try readResult(arena, &tmp);
    try std.testing.expect(std.mem.indexOf(u8, result, "mrc=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "ssh_alive=no") != null);
    const elapsed_txt = std.mem.sliceTo(result[std.mem.indexOf(u8, result, "elapsed=").? + "elapsed=".len ..], ' ');
    const elapsed = try std.fmt.parseInt(u32, std.mem.trim(u8, elapsed_txt, " \n"), 10);
    try std.testing.expect(elapsed <= 5);
    const mac_err = try tmp.dir.readFileAlloc(io, "mac.err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", mac_err);
}

test "gbt rec bose mac leaves both files in the Mac folder starting within 0.5 s" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try setupMacHarness(arena, &tmp);
    const remote_dir = try std.fmt.allocPrint(arena, "{s}/remote", .{h.root});
    try tmp.dir.createDirPath(io, "local");
    try tmp.dir.createDirPath(io, "remote");
    try h.env.put("FAKE_REMOTE_CWD", remote_dir);

    const script = try std.fmt.allocPrint(arena,
        \\set +e
        \\mkfifo bose.in || exit 90
        \\( sleep 0.8; while :; do cat "$FAKE_PCM"; sleep 0.02; done ) > bose.in &
        \\bpid=$!
        \\cd local || exit 91
        \\env --default-signal=INT "{s}" rec bose mac > out 2> err &
        \\mpid=$!
        \\bstart= mstart= i=0
        \\while [ "$i" -lt 400 ]; do
        \\  if [ -z "$bstart" ]; then
        \\    for f in "{s}"/gbt.*/bose.wav; do
        \\      [ -f "$f" ] || continue
        \\      if [ "$(wc -c < "$f")" -gt 44 ]; then bstart=$(date +%s%N); break; fi
        \\    done
        \\  fi
        \\  if [ -z "$mstart" ]; then
        \\    for f in "{s}"/gbt.*/mac.wav; do
        \\      [ -f "$f" ] || continue
        \\      if [ "$(wc -c < "$f")" -gt 44 ]; then mstart=$(date +%s%N); break; fi
        \\    done
        \\  fi
        \\  [ -n "$bstart" ] && [ -n "$mstart" ] && break
        \\  sleep 0.02
        \\  i=$((i+1))
        \\done
        \\sleep 0.3
        \\kill -INT "$mpid"
        \\wait "$mpid"; rc=$?
        \\kill "$bpid" 2>/dev/null
        \\wait "$bpid" 2>/dev/null
        \\sleep 0.2
        \\rpid=$(cat "{s}/rec.pid" 2>/dev/null)
        \\if [ -n "$rpid" ] && kill -0 "$rpid" 2>/dev/null; then
        \\  st=; [ -r "/proc/$rpid/stat" ] && read -r _ _ st _ < "/proc/$rpid/stat" 2>/dev/null
        \\  if [ "$st" = Z ]; then rec_alive=no; else rec_alive=yes; fi
        \\else rec_alive=no; fi
        \\leftover=$(ls -d "{s}"/gbt.* 2>/dev/null | wc -l | tr -d ' ')
        \\printf 'rc=%s bstart=%s mstart=%s rec_alive=%s leftover=%s\n' \
        \\  "$rc" "${{bstart:-none}}" "${{mstart:-none}}" "$rec_alive" "$leftover" > "{s}/result"
        \\exit 0
    , .{ h.mac_gbt, h.root, h.root, h.root, h.root, h.root });
    const r = try runShell(arena, h.root, script, &h.env);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const result = try readResult(arena, &tmp);
    try std.testing.expect(std.mem.indexOf(u8, result, "rc=0 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "rec_alive=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "leftover=0") != null);
    const b_field = std.mem.sliceTo(result[std.mem.indexOf(u8, result, "bstart=").? + "bstart=".len ..], ' ');
    const m_field = std.mem.sliceTo(result[std.mem.indexOf(u8, result, "mstart=").? + "mstart=".len ..], ' ');
    try std.testing.expect(!std.mem.eql(u8, b_field, "none"));
    try std.testing.expect(!std.mem.eql(u8, m_field, "none"));
    const bstart = try std.fmt.parseInt(u64, b_field, 10);
    const mstart = try std.fmt.parseInt(u64, m_field, 10);
    const skew = if (bstart > mstart) bstart - mstart else mstart - bstart;
    try std.testing.expect(skew <= 500 * std.time.ns_per_ms);

    const bose_wav = try tmp.dir.readFileAlloc(io, "local/bose.wav", arena, .limited(1 << 22));
    try checkWav(bose_wav, 0);
    try std.testing.expect(bose_wav.len > 44 + 2048);
    const mac_wav = try tmp.dir.readFileAlloc(io, "local/mac.wav", arena, .limited(1 << 22));
    try checkWav(mac_wav, 0);
    try std.testing.expect(mac_wav.len > 44 + 2048);
    const launcher_err = try tmp.dir.readFileAlloc(io, "local/err", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", launcher_err);
    const launcher_out = try tmp.dir.readFileAlloc(io, "local/out", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("", launcher_out);
}

test "install-mac installs the gbt launcher and builds mac-recorder with clang" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [4096]u8 = undefined;
    const root = try arena.dupe(u8, root_buf[0..try tmp.dir.realPath(io, &root_buf)]);

    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("GBT_BIN_DIR", try std.fmt.allocPrint(arena, "{s}/installed", .{root}));
    try env.put("GBT_CLANG", try std.fmt.allocPrint(arena, "{s}/fake-clang", .{root}));
    try env.put("FAKE_CLANG_ARGS", try std.fmt.allocPrint(arena, "{s}/clang.args", .{root}));
    const fake_clang =
        \\#!/bin/sh
        \\out=
        \\args="$*"
        \\while [ "$#" -gt 0 ]; do
        \\  if [ "$1" = "-o" ]; then out=$2; shift 2; else shift; fi
        \\done
        \\[ -n "$out" ] || exit 1
        \\printf '#!/bin/sh\nexit 0\n' > "$out"
        \\chmod 755 "$out"
        \\printf '%s\n' "$args" > "$FAKE_CLANG_ARGS"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-clang", .data = fake_clang });
    const mode = try runShell(arena, root, "chmod +x fake-clang", &env);
    try std.testing.expectEqual(@as(u8, 0), mode.code);

    const installer = try std.Io.Dir.cwd().realPathFileAlloc(io, "packaging/install-mac.sh", arena);
    const r = try runShell(arena, root, installer, &env);
    try std.testing.expectEqual(@as(u8, 0), r.code);

    const args = try tmp.dir.readFileAlloc(io, "clang.args", arena, .limited(4096));
    try std.testing.expect(std.mem.indexOf(u8, args, "mac-recorder.c") != null);
    try std.testing.expect(std.mem.indexOf(u8, args, "-framework AudioToolbox") != null);
    const installed_gbt = try tmp.dir.readFileAlloc(io, "installed/gbt", arena, .limited(1 << 20));
    const source_gbt = try std.Io.Dir.cwd().readFileAlloc(io, "packaging/gbt", arena, .limited(1 << 20));
    try std.testing.expectEqualStrings(source_gbt, installed_gbt);
    const recorder = try tmp.dir.readFileAlloc(io, "installed/mac-recorder", arena, .limited(4096));
    try std.testing.expect(std.mem.startsWith(u8, recorder, "#!/bin/sh"));
    const exec_check = try runShell(arena, root, "[ -x installed/gbt ] && [ -x installed/mac-recorder ]", &env);
    try std.testing.expectEqual(@as(u8, 0), exec_check.code);
}
