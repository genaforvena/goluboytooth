//! No-radio regression tests for `packaging/gbt-audio.sh`: fake pactl/pw-play/netaudio in a
//! temporary PATH exercise the default-sink fallback and the move-failure restart.
const std = @import("std");

const Fixture = struct {
    out: []const u8,
    log: []const u8,
    state: []const u8,
    sleep_log: []const u8,
    volume: []const u8,
};

const fake_pactl =
    \\#!/bin/sh
    \\printf '%s\n' "$*" >> "$FAKE_LOG"
    \\case "$1" in
    \\  list)
    \\    case "$2 $3" in
    \\      "short sinks")
    \\        if [ "${FAKE_PROFILE_SWITCH:-0}" = 1 ] && [ -f "$FAKE_MOVED" ]; then
    \\          n=0
    \\          [ -f "$FAKE_TICKS" ] && n=$(cat "$FAKE_TICKS")
    \\          n=$((n + 1))
    \\          printf '%s\n' "$n" > "$FAKE_TICKS"
    \\          if [ "$n" -eq 1 ]; then
    \\            printf '48 alsa_output.default\n'
    \\            printf '99 48\n' > "$FAKE_STATE"
    \\          elif [ "$n" -eq 2 ]; then
    \\            printf '48 alsa_output.default\n'
    \\          else
    \\            printf '48 alsa_output.default\n'
    \\            printf '3736 bluez_output.aa_bb_cc_dd_ee_ff.1\n'
    \\          fi
    \\        else
    \\          printf '48 alsa_output.default\n'
    \\          printf '3735 bluez_output.aa_bb_cc_dd_ee_ff.1\n'
    \\        fi
    \\        ;;
    \\      "short sink-inputs")
    \\        if [ -f "$FAKE_STATE" ]; then cat "$FAKE_STATE"; fi
    \\        ;;
    \\    esac
    \\    ;;
    \\  set-sink-volume)
    \\    printf '%s\n' "${3%\%}" > "$FAKE_VOLUME"
    \\    ;;
    \\  get-sink-volume)
    \\    v=100
    \\    [ -f "$FAKE_VOLUME" ] && v=$(cat "$FAKE_VOLUME")
    \\    printf 'Volume: front-left: 65536 / %s%% / 0.00 dB\n' "$v"
    \\    ;;
    \\  move-sink-input)
    \\    if [ "${FAKE_FAIL_MOVE:-0}" != 1 ]; then
    \\      printf '%s %s\n' "$2" "$3" > "$FAKE_STATE"
    \\      : > "$FAKE_MOVED"
    \\    fi
    \\    ;;
    \\esac
    \\exit 0
;

const fake_pw_play =
    \\#!/bin/sh
    \\# Simulate pw-play falling back to the default sink despite --target.
    \\printf '99 48\n' > "$FAKE_STATE"
    \\/bin/sleep "${FAKE_PLAY_SLEEP:-1}"
;

const fake_netaudio =
    \\#!/bin/sh
    \\while :; do
    \\  printf 'x' || exit 0
    \\  /bin/sleep 0.05
    \\done
;

const fake_sleep =
    \\#!/bin/sh
    \\printf '%s\n' "$1" >> "$FAKE_SLEEP_LOG"
    \\# The bridge's post-playback retry sleep ends this fake run by stopping the bridge.
    \\# A one-second monitor sleep also ends it: the invalid-interval tests expect sleep 1.
    \\if [ "$1" = "2" ] || [ "$1" = "1" ]; then
    \\  if [ -n "${FAKE_RESTART_VOLUME:-}" ]; then
    \\    n=0
    \\    [ -f "$FAKE_RESTART_COUNT" ] && n=$(cat "$FAKE_RESTART_COUNT")
    \\    n=$((n + 1))
    \\    printf '%s\n' "$n" > "$FAKE_RESTART_COUNT"
    \\    if [ "$n" -eq 1 ]; then
    \\      printf '%s\n' "$FAKE_RESTART_VOLUME" > "$FAKE_VOLUME_FILE"
    \\      /bin/sleep 0.05
    \\      exit 0
    \\    fi
    \\  fi
    \\  kill -TERM "$PPID" 2>/dev/null
    \\  exit 0
    \\fi
    \\case "$1" in
    \\  0.2) exec /bin/sleep "$1" ;;
    \\esac
    \\# Any other verify value is the bug under test; stop immediately so the test fails fast.
    \\kill -TERM "$PPID" 2>/dev/null
    \\exit 0
;

fn runBridge(
    arena: std.mem.Allocator,
    fail_move: bool,
    profile_switch: bool,
    verify_interval: []const u8,
    volume_text: ?[]const u8,
    restart_change: ?[]const u8,
) !Fixture {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");

    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pactl", .data = fake_pactl });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pw-play", .data = fake_pw_play });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/netaudio", .data = fake_netaudio });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/sleep", .data = fake_sleep });
    for ([_][]const u8{ "bin/pactl", "bin/pw-play", "bin/netaudio", "bin/sleep" }) |name| {
        try tmp.dir.setFilePermissions(io, name, .executable_file, .{});
    }
    // Placeholder address, not a real device.
    try tmp.dir.writeFile(io, .{
        .sub_path = "devices.json",
        .data = "{\"address\": \"AA:BB:CC:DD:EE:FF\"}\n",
    });

    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const bin = try std.fmt.allocPrint(arena, "{s}/bin", .{root});
    const devices = try std.fmt.allocPrint(arena, "{s}/devices.json", .{root});
    const state = try std.fmt.allocPrint(arena, "{s}/state", .{root});
    const log = try std.fmt.allocPrint(arena, "{s}/log", .{root});
    const sleep_log = try std.fmt.allocPrint(arena, "{s}/sleep-log", .{root});
    const status = try std.fmt.allocPrint(arena, "{s}/status", .{root});
    const volume_file = try std.fmt.allocPrint(arena, "{s}/volume", .{root});
    const volume_state = try std.fmt.allocPrint(arena, "{s}/sink-volume", .{root});
    const restart_count = try std.fmt.allocPrint(arena, "{s}/restart-count", .{root});
    if (volume_text) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "volume", .data = text });
    }
    const moved = try std.fmt.allocPrint(arena, "{s}/moved", .{root});
    const ticks = try std.fmt.allocPrint(arena, "{s}/ticks", .{root});
    const path = try std.fmt.allocPrint(arena, "{s}:/usr/bin:/bin", .{bin});

    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", path);
    try env.put("GBT_DEVICES", devices);
    try env.put("GBT_NETAUDIO", try std.fmt.allocPrint(arena, "{s}/netaudio", .{bin}));
    try env.put("GBT_LINK_STATUS", status);
    try env.put("GBT_VOLUME_FILE", volume_file);
    try env.put("FAKE_VOLUME_FILE", volume_file);
    if (restart_change) |text| {
        try env.put("FAKE_RESTART_VOLUME", text);
        try env.put("FAKE_RESTART_COUNT", restart_count);
    }
    try env.put("FAKE_VOLUME", volume_state);
    try env.put("GBT_PORT", "47990");
    try env.put("FAKE_STATE", state);
    try env.put("FAKE_LOG", log);
    try env.put("FAKE_SLEEP_LOG", sleep_log);
    try env.put("FAKE_FAIL_MOVE", if (fail_move) "1" else "0");
    try env.put("FAKE_MOVED", moved);
    try env.put("FAKE_TICKS", ticks);
    try env.put("FAKE_PROFILE_SWITCH", if (profile_switch) "1" else "0");
    try env.put("FAKE_PLAY_SLEEP", if (profile_switch) "2" else "1");
    try env.put("GBT_VERIFY_INTERVAL", verify_interval);

    const result = try std.process.run(arena, io, .{
        .argv = &.{ "/bin/sh", "packaging/gbt-audio.sh" },
        .environ_map = &env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    return .{
        .out = result.stdout,
        .log = try tmp.dir.readFileAlloc(io, "log", arena, .limited(1 << 20)),
        .state = try tmp.dir.readFileAlloc(io, "state", arena, .limited(1 << 20)),
        .sleep_log = try tmp.dir.readFileAlloc(io, "sleep-log", arena, .limited(1 << 20)),
        .volume = tmp.dir.readFileAlloc(io, "sink-volume", arena, .limited(1 << 20)) catch "",
    };
}

test "default-sink fallback is moved to the speaker sink and logged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, false, false, "0.2", null, null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream landed on another sink; moving it to the speaker") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream linked to the speaker sink") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 60%") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "aa_bb") == null);

    try std.testing.expect(std.mem.find(u8, f.log, "move-sink-input 99 3735") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "set-sink-volume bluez_output.aa_bb_cc_dd_ee_ff.1 60%") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "default-sink") == null);

    try std.testing.expectEqualStrings("99 3735\n", f.state);
}

test "a stream that cannot be moved is restarted, never reported linked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, true, false, "0.2", null, null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream landed on another sink; moving it to the speaker") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream not on the speaker sink; restarting") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream linked to the speaker sink") == null);
    try std.testing.expectEqualStrings("99 48\n", f.state);
}

test "a profile switch mid-stream moves the fallen-back stream when the speaker sink returns" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, false, true, "0.2", null, null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream linked to the speaker sink") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink lost; waiting for it to return") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream left the speaker sink; moving it back") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream not on the speaker sink; restarting") == null);
    try std.testing.expect(std.mem.find(u8, f.out, "aa_bb") == null);
    try std.testing.expect(std.mem.find(u8, f.log, "move-sink-input 99 3736") != null);
    try std.testing.expectEqualStrings("99 3736\n", f.state);
}

test "a malformed or zero verify interval falls back to one second" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "abc", "0", "-1", "", "1.2.3", " ", "0.0001", "0.05" }) |bad| {
        const f = try runBridge(arena, false, false, bad, null, null);
        try std.testing.expect(std.mem.find(u8, f.sleep_log, "1\n") != null);
        if (bad.len > 0) {
            const line = try std.fmt.allocPrint(arena, "{s}\n", .{bad});
            try std.testing.expect(std.mem.find(u8, f.sleep_log, line) == null);
        }
    }
}

test "configured volume is applied at start and logged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, false, false, "0.2", " \t35\r\n", null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 35%") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "set-sink-volume bluez_output.aa_bb_cc_dd_ee_ff.1 35%") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "volume 100%") == null);
    try std.testing.expectEqualStrings("35\n", f.volume);
}

test "a changed volume survives a forced pipeline restart" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, true, false, "0.2", "35\n", "25\n");
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 35%") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 25%") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "set-sink-volume bluez_output.aa_bb_cc_dd_ee_ff.1 35%") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "set-sink-volume bluez_output.aa_bb_cc_dd_ee_ff.1 25%") != null);
    try std.testing.expectEqualStrings("25\n", f.volume);
}

test "a malformed volume file falls back to the default speech volume" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "abc\n", "101\n", "-1\n", "\n", "007\n", "3 5\n", "3\t5\n", "3\n5\n" }) |bad| {
        const f = try runBridge(arena, false, false, "0.2", bad, null);
        try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 60%") != null);
        try std.testing.expectEqualStrings("60\n", f.volume);
    }
}
