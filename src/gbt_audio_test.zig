//! No-radio regression tests for `packaging/gbt-audio.sh`: fake pactl/pw-play/netaudio in a
//! temporary PATH exercise the default-sink fallback and the move-failure restart.
const std = @import("std");

const Fixture = struct {
    out: []const u8,
    log: []const u8,
    state: []const u8,
};

const fake_pactl =
    \\#!/bin/sh
    \\printf '%s\n' "$*" >> "$FAKE_LOG"
    \\case "$1" in
    \\  list)
    \\    case "$2 $3" in
    \\      "short sinks")
    \\        printf '48 alsa_output.default\n'
    \\        printf '3735 bluez_output.aa_bb_cc_dd_ee_ff.1\n'
    \\        ;;
    \\      "short sink-inputs")
    \\        if [ -f "$FAKE_STATE" ]; then cat "$FAKE_STATE"; fi
    \\        ;;
    \\    esac
    \\    ;;
    \\  set-sink-volume) ;;
    \\  get-sink-volume)
    \\    printf 'Volume: front-left: 65536 / 100%% / 0.00 dB\n'
    \\    ;;
    \\  move-sink-input)
    \\    if [ "${FAKE_FAIL_MOVE:-0}" != 1 ]; then
    \\      printf '%s %s\n' "$2" "$3" > "$FAKE_STATE"
    \\    fi
    \\    ;;
    \\esac
    \\exit 0
;

const fake_pw_play =
    \\#!/bin/sh
    \\# Simulate pw-play falling back to the default sink despite --target.
    \\printf '99 48\n' > "$FAKE_STATE"
    \\/bin/sleep 1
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
    \\# The bridge's post-playback retry sleep ends this fake run by stopping the bridge.
    \\if [ "$1" = "2" ]; then
    \\  kill -TERM "$PPID" 2>/dev/null
    \\  exit 0
    \\fi
    \\exec /bin/sleep "$1"
;

fn runBridge(arena: std.mem.Allocator, fail_move: bool) !Fixture {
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
    const status = try std.fmt.allocPrint(arena, "{s}/status", .{root});
    const path = try std.fmt.allocPrint(arena, "{s}:/usr/bin:/bin", .{bin});

    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", path);
    try env.put("GBT_DEVICES", devices);
    try env.put("GBT_NETAUDIO", try std.fmt.allocPrint(arena, "{s}/netaudio", .{bin}));
    try env.put("GBT_LINK_STATUS", status);
    try env.put("GBT_PORT", "47990");
    try env.put("FAKE_STATE", state);
    try env.put("FAKE_LOG", log);
    try env.put("FAKE_FAIL_MOVE", if (fail_move) "1" else "0");

    const result = try std.process.run(arena, io, .{
        .argv = &.{ "/bin/sh", "packaging/gbt-audio.sh" },
        .environ_map = &env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    return .{
        .out = result.stdout,
        .log = try tmp.dir.readFileAlloc(io, "log", arena, .limited(1 << 20)),
        .state = try tmp.dir.readFileAlloc(io, "state", arena, .limited(1 << 20)),
    };
}

test "default-sink fallback is moved to the speaker sink and logged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, false);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream landed on another sink; moving it to the speaker") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream linked to the speaker sink") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 100%") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "aa_bb") == null);

    try std.testing.expect(std.mem.find(u8, f.log, "move-sink-input 99 3735") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "set-sink-volume bluez_output.aa_bb_cc_dd_ee_ff.1 100%") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "default-sink") == null);

    try std.testing.expectEqualStrings("99 3735\n", f.state);
}

test "a stream that cannot be moved is restarted, never reported linked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, true);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream landed on another sink; moving it to the speaker") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream not on the speaker sink; restarting") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream linked to the speaker sink") == null);
    try std.testing.expectEqualStrings("99 48\n", f.state);
}
