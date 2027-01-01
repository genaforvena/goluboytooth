//! No-radio regression tests for `packaging/gbt-audio.sh`: fake pactl/pw-play/netaudio in a
//! temporary PATH exercise the default-sink fallback and the move-failure restart.
const std = @import("std");

const Fixture = struct {
    out: []const u8,
    log: []const u8,
    state: []const u8,
    sleep_log: []const u8,
    volume: []const u8,
    stream: []const u8,
    listener: []const u8,
    stray: []const u8,
    profile: []const u8,
    old_dead: []const u8,
    old_subshell: []const u8,
    old_alive: []const u8,
    pw_live: []const u8,
    after_profile: []const u8,
    after_stream: []const u8,
    after_pw_live: []const u8,
    probe: []const u8,
    shared_primary: []const u8,
    shared_sub1: []const u8,
    shared_sub2: []const u8,
    shared_flags: []const u8,
    shared_after_profile: []const u8,
    shared_after_stream: []const u8,
    shared_ca: []const u8,
    shared_probes: []const u8,
    stale_flags: []const u8,
    code: u8,
};

const fake_pactl =
    \\#!/bin/sh
    \\printf '%s\n' "$*" >> "$FAKE_LOG"
    \\# Speaker off: BlueZ removed the card and its source; every profile call fails.
    \\if [ "${FAKE_CARD_MISSING:-0}" = 1 ]; then
    \\  case "$1 $2" in
    \\    "set-card-profile "*) exit 1 ;;
    \\    "list cards"|"list short sources") exit 0 ;;
    \\  esac
    \\fi
    \\case "$1" in
    \\  set-card-profile)
    \\    # pactl entity names are case-sensitive: a lower-case name fails.
    \\    [ "$2" = bluez_card.AA_BB_CC_DD_EE_FF ] || exit 1
    \\    if [ "${FAKE_LIE_SUCCESS_KEEP_PROFILE:-0}" = 1 ] && [ "$3" = a2dp-sink ]; then exit 0; fi
    \\    if [ "${FAKE_HFP_ONLY:-0}" = 1 ] && [ "$3" = a2dp-sink ] && [ "${FAKE_HFP_LIE_SUCCESS:-0}" != 1 ]; then exit 1; fi
    \\    if [ -n "${FAKE_FAIL_PROFILE_FILE:-}" ] && [ -f "$FAKE_FAIL_PROFILE_FILE" ]; then
    \\      rm -f "$FAKE_FAIL_PROFILE_FILE"
    \\      exit 1
    \\    fi
    \\    [ -n "${FAKE_PROFILE_FILE:-}" ] && printf '%s\n' "$3" > "$FAKE_PROFILE_FILE"
    \\    [ -n "${FAKE_PROFILE_FILE:-}" ] && rm -f "$FAKE_PROFILE_FILE.reset-unreadable"
    \\    ;;
    \\  list)
    \\    if [ "$2" = cards ]; then
    \\      if [ -n "${FAKE_PROFILE_FILE:-}" ] && [ -f "$FAKE_PROFILE_FILE.reset-unreadable" ]; then
    \\        printf 'Card #70002\n    Name: bluez_card.AA_BB_CC_DD_EE_FF\n'
    \\        exit 0
    \\      fi
    \\      if [ "${FAKE_CARD_PROFILE_UNREADABLE:-0}" = 1 ]; then
    \\        printf 'Card #70002\n    Name: bluez_card.AA_BB_CC_DD_EE_FF\n'
    \\        exit 0
    \\      fi
    \\      if [ "${FAKE_CARD_TRUNCATED:-0}" = 1 ]; then
    \\        printf 'Card #70002\n    Name: bluez_card.AA_BB_CC_DD_EE_FF\n    Profiles:\n        headset-head-unit-msbc: Headset Head Unit (HSP/HFP, codec mSBC) (sinks: 1, sources: 1, priority: 20, available: yes)\n'
    \\        exit 0
    \\      fi
    \\      if [ "${FAKE_CARD_OTHER_ACTIVE:-0}" = 1 ]; then
    \\        printf 'Card #70002\n    Name: bluez_card.AA_BB_CC_DD_EE_FF\n    Profiles:\n        a2dp-sink: High Fidelity Playback (A2DP Sink) (sinks: 1, sources: 0, priority: 40, available: yes)\nCard #1\n    Name: alsa_card.pci-0000_00_1f.3\n    Active Profile: a2dp-sink\n'
    \\        exit 0
    \\      fi
    \\      if [ "${FAKE_HFP_ONLY:-0}" = 1 ]; then
    \\        printf 'Card #70002\n    Name: bluez_card.AA_BB_CC_DD_EE_FF\n    Profiles:\n        headset-head-unit-cvsd: Headset Head Unit (HSP/HFP, codec CVSD) (sinks: 1, sources: 1, priority: 20, available: yes)\n    Active Profile: headset-head-unit-cvsd\n'
    \\        exit 0
    \\      fi
    \\      prof=a2dp-sink
    \\      [ -n "${FAKE_PROFILE_FILE:-}" ] && [ -f "$FAKE_PROFILE_FILE" ] && prof=$(cat "$FAKE_PROFILE_FILE")
    \\      printf 'Card #70002\n    Name: bluez_card.AA_BB_CC_DD_EE_FF\n    Profiles:\n        a2dp-sink: High Fidelity Playback (A2DP Sink) (sinks: 1, sources: 0, priority: 40, available: yes)\n        headset-head-unit-cvsd: Headset Head Unit (HSP/HFP, codec CVSD) (sinks: 1, sources: 1, priority: 20, available: yes)\n        headset-head-unit-msbc: Headset Head Unit (HSP/HFP, codec mSBC) (sinks: 1, sources: 1, priority: 20, available: yes)\n    Active Profile: %s\n' "$prof"
    \\      exit 0
    \\    fi
    \\    case "$2 $3" in
    \\      "short cards")
    \\        printf '70002 bluez_card.AA_BB_CC_DD_EE_FF module-bluez5-device.c\n'
    \\        ;;
    \\      "short sources")
    \\        if [ "${FAKE_NO_SOURCE:-0}" != 1 ] && [ -n "${FAKE_PROFILE_FILE:-}" ] &&
    \\          [ -f "$FAKE_PROFILE_FILE" ]; then
    \\          case "$(cat "$FAKE_PROFILE_FILE")" in
    \\            headset-head-unit*)
    \\              sid=41
    \\              if [ -n "${FAKE_SOURCE_CALL_FILE:-}" ]; then
    \\                n=0
    \\                [ -f "$FAKE_SOURCE_CALL_FILE" ] && n=$(cat "$FAKE_SOURCE_CALL_FILE")
    \\                n=$((n + 1))
    \\                printf '%s\n' "$n" > "$FAKE_SOURCE_CALL_FILE"
    \\                if [ -n "${FAKE_SOURCE_GAP_FROM:-}" ] && [ -n "${FAKE_SOURCE_GAP_TO:-}" ] &&
    \\                  [ "$n" -ge "$FAKE_SOURCE_GAP_FROM" ] && [ "$n" -le "$FAKE_SOURCE_GAP_TO" ]; then
    \\                  exit 0
    \\                fi
    \\                if [ -n "${FAKE_SOURCE_FLIP_AT:-}" ] && [ "$n" -ge "$FAKE_SOURCE_FLIP_AT" ]; then
    \\                  sid=42
    \\                fi
    \\              fi
    \\              printf '%s bluez_input.aa_bb_cc_dd_ee_ff.1 s16le 1ch 16000Hz RUNNING\n' "$sid"
    \\              ;;
    \\          esac
    \\        fi
    \\        ;;
    \\      "short sinks")
    \\        if [ "${FAKE_LYING_SINK_ID:-0}" = 1 ]; then
    \\          printf 'abc bluez_output.aa_bb_cc_dd_ee_ff.1\n'
    \\        elif [ -n "${FAKE_PRESENT:-}" ] && [ ! -f "$FAKE_PRESENT" ]; then
    \\          :
    \\        elif [ "${FAKE_PROFILE_SWITCH:-0}" = 1 ] && [ -f "$FAKE_MOVED" ]; then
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
    \\          id=3735
    \\          [ -n "${FAKE_SINK_ID_FILE:-}" ] && [ -f "$FAKE_SINK_ID_FILE" ] && id=$(cat "$FAKE_SINK_ID_FILE")
    \\          printf '48 alsa_output.default\n'
    \\          printf '%s bluez_output.aa_bb_cc_dd_ee_ff.1\n' "$id"
    \\        fi
    \\        ;;
    \\      "short sink-inputs")
    \\        if [ "${FAKE_LYING_SINK_ID:-0}" = 1 ]; then
    \\          printf 'abc 48\n'
    \\        elif [ -f "$FAKE_STATE" ]; then cat "$FAKE_STATE"; fi
    \\        ;;
    \\    esac
    \\    ;;
    \\  set-sink-volume)
    \\    if [ -z "${FAKE_FAIL_SET_FILE:-}" ] || [ ! -f "$FAKE_FAIL_SET_FILE" ]; then
    \\      printf '%s\n' "${3%\%}" > "$FAKE_VOLUME"
    \\    fi
    \\    ;;
    \\  get-sink-volume)
    \\    v=100
    \\    [ -f "$FAKE_VOLUME" ] && v=$(cat "$FAKE_VOLUME")
    \\    [ -n "${FAKE_GET_VOLUME:-}" ] && v=$FAKE_GET_VOLUME
    \\    ch="front-left"
    \\    if [ -n "${FAKE_PROFILE_FILE:-}" ] && [ -f "$FAKE_PROFILE_FILE" ]; then
    \\      case "$(cat "$FAKE_PROFILE_FILE")" in headset-head-unit*) ch=mono ;; esac
    \\    fi
    \\    printf 'Volume: %s: 65536 / %s%% / 0.00 dB\n' "$ch" "$v"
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
    \\# Like pw-play seen live with SIGTERM blocked: ignoring TERM must not wedge teardown.
    \\[ "${FAKE_PLAY_IGNORE_TERM:-0}" = 1 ] && trap '' TERM INT
    \\exec /bin/sleep "${FAKE_PLAY_SLEEP:-1}"
;

const fake_pw_record =
    \\#!/bin/sh
    \\printf '%s\n' "$$" >> "${FAKE_PW_RECORD_PID_FILE:-/dev/null}"
    \\printf 'pw-record %s\n' "$*" >> "$FAKE_LOG"
    \\if [ "${FAKE_PW_RECORD_FAIL:-0}" = 1 ]; then
    \\  echo "capture source failed" >&2
    \\  exit 1
    \\fi
    \\if [ "${FAKE_PW_RECORD_STUBBORN:-0}" = 1 ]; then
    \\  # Like pw-record seen live: keep running after the FIFO reader closes.
    \\  trap '' PIPE
    \\  [ "${FAKE_PW_RECORD_IGNORE_TERM:-0}" = 1 ] && trap '' TERM
    \\  while :; do
    \\    printf 'ROOMSPEECH' 2>/dev/null || true
    \\    /bin/sleep 0.02 </dev/null >/dev/null 2>&1
    \\  done
    \\fi
    \\while :; do
    \\  printf 'ROOMSPEECH'
    \\  /bin/sleep 0.02 </dev/null >/dev/null 2>&1
    \\done
;

const fake_netaudio =
    \\#!/bin/sh
    \\printf 'netaudio %s\n' "$*" >> "$FAKE_LOG"
    \\if [ "$1" = "meter" ]; then
    \\  if [ -n "${FAKE_METER_RMS:-}" ]; then
    \\    t=$(date +%s)
    \\    [ -n "${FAKE_METER_TIME:-}" ] && t=$FAKE_METER_TIME
    \\    [ "${FAKE_METER_STALE:-0}" = 1 ] && t=$((t - 60))
    \\    printf '%s %s %s\n' "$t" "$FAKE_METER_RMS" "${FAKE_METER_SHARE:-0}" > "$2.tmp" &&
    \\      mv "$2.tmp" "$2"
    \\  fi
    \\  exec cat
    \\fi
    \\if [ "$1" = "fanout" ]; then
    \\  exec "$FAKE_REAL_NETAUDIO" "$@"
    \\fi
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
    \\  0.1|0.2)
    \\    if [ "$1" = "0.1" ] && [ -n "${FAKE_WAITER_DELAY:-}" ] && [ -n "${FAKE_WAITER_MARKER:-}" ]; then
    \\      if [ ! -f "$FAKE_WAITER_MARKER" ]; then
    \\        : > "$FAKE_WAITER_MARKER"
    \\        exec /bin/sleep "$FAKE_WAITER_DELAY"
    \\      fi
    \\    fi
    \\    if [ "$1" = "0.2" ] && [ -n "${FAKE_TICK_FILE:-}" ]; then
    \\      n=0
    \\      [ -f "$FAKE_TICK_FILE" ] && n=$(cat "$FAKE_TICK_FILE")
    \\      if [ -n "${FAKE_PROBE_AT:-}" ] && [ "$n" -ge "$FAKE_PROBE_AT" ] &&
    \\        [ ! -f "${FAKE_PROBE_FILE:-}" ]; then
    \\        alive=0
    \\        if [ -f "${FAKE_PW_RECORD_PID_FILE:-/dev/null}" ]; then
    \\          while read -r pid; do
    \\            [ -n "$pid" ] || continue
    \\            kill -0 "$pid" 2>/dev/null && alive=$((alive + 1))
    \\          done < "$FAKE_PW_RECORD_PID_FILE"
    \\        fi
    \\        printf 'alive=%s\n' "$alive" > "$FAKE_PROBE_FILE.tmp"
    \\        grep -o '"capture_flowing":[a-z]*' "$GBT_STREAM_STATUS" >> "$FAKE_PROBE_FILE.tmp" 2>/dev/null || true
    \\        mv "$FAKE_PROBE_FILE.tmp" "$FAKE_PROBE_FILE" 2>/dev/null || true
    \\      fi
    \\      n=$((n + 1))
    \\      printf '%s\n' "$n" > "$FAKE_TICK_FILE"
    \\      if [ -n "${FAKE_RECONNECT_TICK:-}" ] && [ "$n" = "$FAKE_RECONNECT_TICK" ]; then
    \\        rm -f "$FAKE_PRESENT"
    \\      fi
    \\      if [ -n "${FAKE_RECONNECT_TICK:-}" ] && [ "$n" = "$((FAKE_RECONNECT_TICK + 1))" ]; then
    \\        printf '3736\n' > "$FAKE_SINK_ID_FILE"
    \\        printf '100\n' > "$FAKE_VOLUME"
    \\        : > "$FAKE_PRESENT"
    \\      fi
    \\      if [ -n "${FAKE_CLEAR_FAIL_TICK:-}" ] && [ "$n" = "$FAKE_CLEAR_FAIL_TICK" ]; then
    \\        rm -f "$FAKE_FAIL_SET_FILE"
    \\      fi
    \\      if [ -n "${FAKE_VANISH_TICK:-}" ] && [ "$n" = "$FAKE_VANISH_TICK" ]; then
    \\        rm -f "$FAKE_STATE"
    \\      fi
    \\      if [ -n "${FAKE_EXTERNAL_RESET_TICK:-}" ] && [ "$n" = "$FAKE_EXTERNAL_RESET_TICK" ]; then
    \\        printf 'a2dp-sink\n' > "$FAKE_PROFILE_FILE"
    \\        [ "${FAKE_ATTACK_UNREADABLE_AFTER_RESET:-0}" = 1 ] && : > "$FAKE_PROFILE_FILE.reset-unreadable"
    \\        [ "${FAKE_ATTACK_FAIL_BLIND:-0}" = 1 ] && : > "$FAKE_FAIL_PROFILE_FILE"
    \\      fi
    \\      if [ -n "${FAKE_EXTERNAL_RESET_TICK2:-}" ] && [ "$n" = "$FAKE_EXTERNAL_RESET_TICK2" ]; then
    \\        printf 'a2dp-sink\n' > "$FAKE_PROFILE_FILE"
    \\        [ "${FAKE_ATTACK_UNREADABLE_AFTER_RESET:-0}" = 1 ] && : > "$FAKE_PROFILE_FILE.reset-unreadable"
    \\      fi
    \\      if [ -n "${FAKE_STOP_TICKS:-}" ] && [ "$n" -ge "$FAKE_STOP_TICKS" ] &&
    \\        { [ -z "${FAKE_PROBE_AT:-}" ] || [ -f "${FAKE_PROBE_FILE:-}" ]; }; then
    \\        [ -n "${FAKE_STOP_MARKER:-}" ] && : > "$FAKE_STOP_MARKER"
    \\        kill -TERM "$PPID" 2>/dev/null
    \\        exit 0
    \\      fi
    \\    fi
    \\    exec /bin/sleep "$1" ;;
    \\esac
    \\# Any other verify value is the bug under test; stop immediately so the test fails fast.
    \\kill -TERM "$PPID" 2>/dev/null
    \\exit 0
;

const Options = struct {
    fail_move: bool = false,
    profile_switch: bool = false,
    play_ignore_term: bool = false,
    vanish_at_tick: ?u8 = null,
    verify_interval: []const u8 = "0.2",
    volume_text: ?[]const u8 = null,
    restart_change: ?[]const u8 = null,
    reconnect: bool = false,
    fail_set: bool = false,
    link_word: ?[]const u8 = null,
    link_stale: bool = false,
    stop_after_ticks: ?u8 = null,
    lying_sink_id: bool = false,
    get_volume: ?[]const u8 = null,
    listener: bool = false,
    listener_reattach: bool = false,
    early_close: bool = false,
    restore_then_early_close: bool = false,
    crash_restart: bool = false,
    capture_fail: bool = false,
    no_source: bool = false,
    source_id_flip: ?u8 = null,
    source_gap_from: ?u8 = null,
    source_gap_to: ?u8 = null,
    external_profile_reset_at: ?u8 = null,
    external_reset2_at: ?u8 = null,
    external_reset_unreadable: bool = false,
    fail_blind_reset: bool = false,
    waiter_delay: ?[]const u8 = null,
    probe_at: ?u8 = null,
    card_profile_unreadable: bool = false,
    card_missing: bool = false,
    listener_cycle: bool = false,
    card_truncated: bool = false,
    card_other_active: bool = false,
    hfp_only: bool = false,
    hfp_lie_success: bool = false,
    a2dp_lie_keep_capture: bool = false,
    mid_close: bool = false,
    pw_record_stubborn: bool = false,
    pw_record_ignore_term: bool = false,
    meter_rms: ?[]const u8 = null,
    meter_share: ?[]const u8 = null,
    meter_time: ?[]const u8 = null,
    meter_stale: bool = false,
    capture_profile: ?[]const u8 = null,
    shared_consumers: bool = false,
    stale_subscribers: bool = false,
    args: []const []const u8 = &.{},
};

var real_netaudio_built = false;
fn realNetaudio(arena: std.mem.Allocator) ![]const u8 {
    const io = std.testing.io;
    const path = ".zig-cache/tmp/gbt-test-netaudio-linux";
    if (!real_netaudio_built) {
        std.Io.Dir.cwd().createDirPath(io, ".zig-cache/tmp") catch {};
        const zig = if (std.process.Environ.getPosix(std.testing.environ, "GBT_ZIG")) |z| z else "zig";
        const emit = try std.fmt.allocPrint(arena, "-femit-bin={s}", .{path});
        const result = try std.process.run(arena, io, .{
            .argv = &.{
                zig,           "build-exe",                          "src/netaudio.zig", "-O", "ReleaseSafe",
                "--cache-dir", ".zig-cache/gbt-test-netaudio-cache", emit,
            },
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 20),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
        });
        if (!result.term.success()) {
            std.debug.print("netaudio build failed: {s}\n", .{result.stderr});
            return error.NetaudioBuildFailed;
        }
        real_netaudio_built = true;
    }
    return path;
}

fn runBridge(arena: std.mem.Allocator, opts: Options) !Fixture {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");

    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pactl", .data = fake_pactl });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pw-play", .data = fake_pw_play });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pw-record", .data = fake_pw_record });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/netaudio", .data = fake_netaudio });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/sleep", .data = fake_sleep });
    for ([_][]const u8{ "bin/pactl", "bin/pw-play", "bin/pw-record", "bin/netaudio", "bin/sleep" }) |name| {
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
    const stream_status = try std.fmt.allocPrint(arena, "{s}/stream-status", .{root});
    const volume_file = try std.fmt.allocPrint(arena, "{s}/volume", .{root});
    const volume_state = try std.fmt.allocPrint(arena, "{s}/sink-volume", .{root});
    const restart_count = try std.fmt.allocPrint(arena, "{s}/restart-count", .{root});
    const capture_fifo = try std.fmt.allocPrint(arena, "{s}/capture.fifo", .{root});
    const capture_dir = try std.fmt.allocPrint(arena, "{s}/capture.d", .{root});
    const fan_chunk = try std.fmt.allocPrint(arena, "{s}/fan-chunk", .{root});
    const listener_out = try std.fmt.allocPrint(arena, "{s}/listener", .{root});
    const profile_file = try std.fmt.allocPrint(arena, "{s}/profile", .{root});
    if (opts.volume_text) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "volume", .data = text });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "profile", .data = if (opts.hfp_only or opts.a2dp_lie_keep_capture or opts.restore_then_early_close) "headset-head-unit-cvsd\n" else "a2dp-sink\n" });
    const moved = try std.fmt.allocPrint(arena, "{s}/moved", .{root});
    const ticks = try std.fmt.allocPrint(arena, "{s}/ticks", .{root});
    const tick_file = try std.fmt.allocPrint(arena, "{s}/tick", .{root});
    const present = try std.fmt.allocPrint(arena, "{s}/present", .{root});
    const sink_id_file = try std.fmt.allocPrint(arena, "{s}/sink-id", .{root});
    const fail_set_file = try std.fmt.allocPrint(arena, "{s}/fail-set", .{root});
    const path = try std.fmt.allocPrint(arena, "{s}:/usr/bin:/bin", .{bin});

    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", path);
    try env.put("GBT_DEVICES", devices);
    try env.put("GBT_NETAUDIO", try std.fmt.allocPrint(arena, "{s}/netaudio", .{bin}));
    try env.put("GBT_LINK_STATUS", status);
    try env.put("GBT_STREAM_STATUS", stream_status);
    try env.put("GBT_VOLUME_FILE", volume_file);
    try env.put("FAKE_VOLUME_FILE", volume_file);
    try env.put("GBT_CAPTURE_FIFO", capture_fifo);
    try env.put("GBT_CAPTURE_DIR", capture_dir);
    try env.put("FAKE_FAN_CHUNK", fan_chunk);
    try env.put("FAKE_REAL_NETAUDIO", try realNetaudio(arena));
    if (opts.capture_profile) |p| try env.put("GBT_CAPTURE_PROFILE", p);
    try env.put("FAKE_LISTENER_OUT", listener_out);
    try env.put("FAKE_PROFILE_FILE", profile_file);
    try env.put("FAKE_PW_RECORD_PID_FILE", try std.fmt.allocPrint(arena, "{s}/pw-record-pids", .{root}));
    try env.put("FAKE_PW_RECORD_FAIL", if (opts.capture_fail) "1" else "0");
    try env.put("FAKE_PW_RECORD_STUBBORN", if (opts.pw_record_stubborn) "1" else "0");
    try env.put("FAKE_PW_RECORD_IGNORE_TERM", if (opts.pw_record_ignore_term) "1" else "0");
    if (opts.meter_rms) |rms| {
        try env.put("FAKE_METER_RMS", rms);
        try env.put("FAKE_METER_SHARE", opts.meter_share orelse "0");
        if (opts.meter_time) |t| try env.put("FAKE_METER_TIME", t);
        if (opts.meter_stale) try env.put("FAKE_METER_STALE", "1");
    }
    try env.put("FAKE_NO_SOURCE", if (opts.no_source) "1" else "0");
    if (opts.source_id_flip != null or opts.source_gap_from != null) {
        try env.put("FAKE_SOURCE_CALL_FILE", try std.fmt.allocPrint(arena, "{s}/source-calls", .{root}));
    }
    if (opts.source_id_flip) |flip| try env.put("FAKE_SOURCE_FLIP_AT", try std.fmt.allocPrint(arena, "{d}", .{flip}));
    if (opts.source_gap_from) |from| try env.put("FAKE_SOURCE_GAP_FROM", try std.fmt.allocPrint(arena, "{d}", .{from}));
    if (opts.source_gap_to) |to| try env.put("FAKE_SOURCE_GAP_TO", try std.fmt.allocPrint(arena, "{d}", .{to}));
    if (opts.waiter_delay) |d| {
        try env.put("FAKE_WAITER_DELAY", d);
        try env.put("FAKE_WAITER_MARKER", try std.fmt.allocPrint(arena, "{s}/waiter-delayed", .{root}));
    }
    if (opts.probe_at) |t| {
        try env.put("FAKE_PROBE_AT", try std.fmt.allocPrint(arena, "{d}", .{t}));
        try env.put("FAKE_PROBE_FILE", try std.fmt.allocPrint(arena, "{s}/probe", .{root}));
    }
    try env.put("FAKE_CARD_PROFILE_UNREADABLE", if (opts.card_profile_unreadable) "1" else "0");
    try env.put("FAKE_CARD_MISSING", if (opts.card_missing) "1" else "0");
    try env.put("FAKE_CARD_TRUNCATED", if (opts.card_truncated) "1" else "0");
    try env.put("FAKE_CARD_OTHER_ACTIVE", if (opts.card_other_active) "1" else "0");
    try env.put("FAKE_HFP_ONLY", if (opts.hfp_only) "1" else "0");
    try env.put("FAKE_HFP_LIE_SUCCESS", if (opts.hfp_lie_success) "1" else "0");
    try env.put("FAKE_LIE_SUCCESS_KEEP_PROFILE", if (opts.a2dp_lie_keep_capture) "1" else "0");
    if (opts.restart_change) |text| {
        try env.put("FAKE_RESTART_VOLUME", text);
        try env.put("FAKE_RESTART_COUNT", restart_count);
    }
    try env.put("TMPDIR", root);
    try env.put("FAKE_VOLUME", volume_state);
    try env.put("GBT_PORT", "47990");
    try env.put("FAKE_STATE", state);
    try env.put("FAKE_LOG", log);
    try env.put("FAKE_SLEEP_LOG", sleep_log);
    try env.put("FAKE_FAIL_MOVE", if (opts.fail_move) "1" else "0");
    try env.put("FAKE_MOVED", moved);
    try env.put("FAKE_TICKS", ticks);
    try env.put("FAKE_TICK_FILE", tick_file);
    try env.put("FAKE_PROFILE_SWITCH", if (opts.profile_switch) "1" else "0");
    // Mid-close tests wait for a listener-close teardown (recorder stop can take a full
    // second); keep the playback pipeline alive until the test stops the bridge so a
    // fake sleep 2 never ends the bridge mid-observation.
    try env.put("FAKE_PLAY_SLEEP", if (opts.play_ignore_term) "30" else if (opts.profile_switch) "2" else if (opts.mid_close or opts.listener_reattach or opts.listener_cycle or opts.shared_consumers or opts.stale_subscribers) "30" else if (opts.listener or opts.crash_restart) "5" else "1");
    try env.put("FAKE_PLAY_IGNORE_TERM", if (opts.play_ignore_term) "1" else "0");
    if (opts.vanish_at_tick) |t| try env.put("FAKE_VANISH_TICK", try std.fmt.allocPrint(arena, "{d}", .{t}));
    try env.put("GBT_VERIFY_INTERVAL", opts.verify_interval);
    if (opts.lying_sink_id) try env.put("FAKE_LYING_SINK_ID", "1");
    if (opts.get_volume) |v| try env.put("FAKE_GET_VOLUME", v);
    if (opts.reconnect) {
        try tmp.dir.writeFile(io, .{ .sub_path = "present", .data = "" });
        try tmp.dir.writeFile(io, .{ .sub_path = "sink-id", .data = "3735\n" });
        try env.put("FAKE_PRESENT", present);
        try env.put("FAKE_SINK_ID_FILE", sink_id_file);
        try env.put("FAKE_RECONNECT_TICK", "2");
    }
    if (opts.fail_set) {
        try tmp.dir.writeFile(io, .{ .sub_path = "fail-set", .data = "" });
        try env.put("FAKE_FAIL_SET_FILE", fail_set_file);
        try env.put("FAKE_CLEAR_FAIL_TICK", "3");
    }
    if (opts.external_profile_reset_at) |t| {
        try env.put("FAKE_EXTERNAL_RESET_TICK", try std.fmt.allocPrint(arena, "{d}", .{t}));
        if (opts.external_reset_unreadable) {
            try env.put("FAKE_ATTACK_UNREADABLE_AFTER_RESET", "1");
        }
    }
    if (opts.external_reset2_at) |t| {
        try env.put("FAKE_EXTERNAL_RESET_TICK2", try std.fmt.allocPrint(arena, "{d}", .{t}));
        if (opts.external_reset_unreadable) {
            try env.put("FAKE_ATTACK_UNREADABLE_AFTER_RESET", "1");
        }
    }
    try env.put("FAKE_FAIL_PROFILE_FILE", try std.fmt.allocPrint(arena, "{s}/fail-profile", .{root}));
    if (opts.fail_blind_reset) try env.put("FAKE_ATTACK_FAIL_BLIND", "1");
    if (opts.stop_after_ticks) |stop_ticks| {
        try env.put("FAKE_STOP_MARKER", try std.fmt.allocPrint(arena, "{s}/stopping", .{root}));
        try env.put("FAKE_STOP_TICKS", try std.fmt.allocPrint(arena, "{d}", .{stop_ticks}));
    }
    if (opts.link_word) |word| {
        try tmp.dir.writeFile(io, .{ .sub_path = "status", .data = word });
        if (opts.link_stale) {
            const file = try tmp.dir.openFile(io, "status", .{ .mode = .read_write });
            defer file.close(io);
            const now = std.Io.Timestamp.now(io, .real);
            try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{
                .nanoseconds = now.nanoseconds - 60 * std.time.ns_per_s,
            } } });
        }
    }
    const base_argv = try arena.alloc([]const u8, 2 + opts.args.len);
    base_argv[0] = "/bin/sh";
    base_argv[1] = "packaging/gbt-audio.sh";
    @memcpy(base_argv[2..], opts.args);
    const result = if (opts.crash_restart)
        try std.process.run(arena, io, .{
            .argv = &.{
                "/bin/sh", "-c",
                \\( while [ ! -p "$GBT_CAPTURE_FIFO" ]; do /bin/sleep 0.01; done; exec cat "$GBT_CAPTURE_FIFO" > "$FAKE_LISTENER_OUT" ) & r=$!
                \\trap 'while read -r _kp; do [ -n "$_kp" ] || continue; kill -9 "$_kp" 2>/dev/null; done < "$FAKE_PW_RECORD_PID_FILE" 2>/dev/null' EXIT TERM INT
                \\alive() { kill -0 "$1" 2>/dev/null || return 1; read -r _ _ st _ < "/proc/$1/stat" 2>/dev/null || return 0; [ "$st" != Z ]; }
                \\/bin/sh packaging/gbt-audio.sh & p1=$!
                \\i=0
                \\while ! grep -q '"capture_flowing":true' "$GBT_STREAM_STATUS" 2>/dev/null; do
                \\  /bin/sleep 0.05
                \\  i=$((i+1))
                \\  [ "$i" -ge 100 ] && break
                \\done
                \\while [ ! -s "$FAKE_PW_RECORD_PID_FILE" ] && [ "$i" -lt 200 ]; do /bin/sleep 0.05; i=$((i+1)); done
                \\old=$(cat "$GBT_STREAM_STATUS.capture.pid" 2>/dev/null)
                \\old_pw=$(tail -n 1 "$FAKE_PW_RECORD_PID_FILE" 2>/dev/null)
                \\if [ -n "$old" ] && [ "$old" != "$p1" ]; then printf '1\n' > "$GBT_STREAM_STATUS.old-subshell"; else printf '0\n' > "$GBT_STREAM_STATUS.old-subshell"; fi
                \\kill -9 "$p1" 2>/dev/null
                \\wait "$p1" 2>/dev/null
                \\if alive "$old" && alive "$old_pw"; then printf '1\n' > "$GBT_STREAM_STATUS.old-alive"; else printf '0\n' > "$GBT_STREAM_STATUS.old-alive"; fi
                \\rm -f "$FAKE_STATE"
                \\# Keep the old listener open while the next bridge starts so it must reap the old capture.
                \\/bin/sh packaging/gbt-audio.sh & p2=$!
                \\i=0
                \\while { [ ! -s "$GBT_STREAM_STATUS.capture.pid" ] || [ "$(cat "$GBT_STREAM_STATUS.capture.pid" 2>/dev/null)" = "$old" ]; } && [ "$i" -lt 100 ]; do
                \\  /bin/sleep 0.05
                \\  i=$((i+1))
                \\done
                \\i=0
                \\while { alive "$old" || alive "$old_pw"; } && [ "$i" -lt 100 ]; do /bin/sleep 0.05; i=$((i+1)); done
                \\if alive "$old" || alive "$old_pw"; then printf '0\n' > "$GBT_STREAM_STATUS.old-dead"; else printf '1\n' > "$GBT_STREAM_STATUS.old-dead"; fi
                \\kill -9 "$r" 2>/dev/null
                \\wait "$r" 2>/dev/null
                \\i=0
                \\while [ "$(cat "$FAKE_PROFILE_FILE" 2>/dev/null)" != "a2dp-sink" ] ||
                \\      ! grep -q '"capture_flowing":false' "$GBT_STREAM_STATUS" 2>/dev/null ||
                \\      ! grep -q '"speaker_sink":"3735"' "$GBT_STREAM_STATUS" 2>/dev/null ||
                \\      ! grep -q '"linked":true' "$GBT_STREAM_STATUS" 2>/dev/null; do
                \\  /bin/sleep 0.05
                \\  i=$((i+1))
                \\  [ "$i" -ge 100 ] && break
                \\done
                \\kill -TERM "$p2" 2>/dev/null
                \\wait "$p2"
                \\rc=$?
                \\live=0
                \\i=0
                \\while [ "$i" -lt 100 ]; do
                \\  live=0
                \\  while read -r pid; do [ -n "$pid" ] || continue; alive "$pid" && live=$((live+1)); done < "$FAKE_PW_RECORD_PID_FILE"
                \\  [ "$live" -eq 0 ] && break
                \\  /bin/sleep 0.05
                \\  i=$((i+1))
                \\done
                \\printf '%s\n' "$live" > "$GBT_STREAM_STATUS.pw-live"
                \\while read -r pid; do [ -n "$pid" ] || continue; kill -9 "$pid" 2>/dev/null; done < "$FAKE_PW_RECORD_PID_FILE"
                \\exit $rc
            },
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        })
    else if (opts.restore_then_early_close)
        try std.process.run(arena, io, .{
            .argv = &.{
                "/bin/sh", "-c",
                \\( while [ ! -p "$GBT_CAPTURE_FIFO" ]; do /bin/sleep 0.01; done
                \\i=0
                \\while [ "$(cat "$FAKE_PROFILE_FILE" 2>/dev/null)" != a2dp-sink ] && [ "$i" -lt 100 ]; do /bin/sleep 0.05; i=$((i+1)); done
                \\exec 3< "$GBT_CAPTURE_FIFO"
                \\i=0
                \\while [ "$(cat "$FAKE_PROFILE_FILE" 2>/dev/null)" != headset-head-unit-cvsd ] && [ "$i" -lt 100 ]; do /bin/sleep 0.05; i=$((i+1)); done
                \\exec 3<&-
                \\) & r=$!; /bin/sh packaging/gbt-audio.sh; rc=$?; wait $r; exit $rc
            },
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(15), .clock = .awake } },
        })
    else if (opts.early_close)
        try std.process.run(arena, io, .{
            .argv = &.{
                "/bin/sh",                                                                                                                                                                       "-c",
                "( while [ ! -p \"$GBT_CAPTURE_FIFO\" ]; do /bin/sleep 0.01; done; exec 3< \"$GBT_CAPTURE_FIFO\"; exec 3<&- ) & r=$!; /bin/sh packaging/gbt-audio.sh; rc=$?; wait $r; exit $rc",
            },
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        })
    else if (opts.mid_close)
        try std.process.run(arena, io, .{
            .argv = &.{
                "/bin/sh", "-c",
                \\( while [ ! -p "$GBT_CAPTURE_FIFO" ]; do /bin/sleep 0.01; done; exec cat "$GBT_CAPTURE_FIFO" > "$FAKE_LISTENER_OUT" ) & r=$!
                \\/bin/sh packaging/gbt-audio.sh & p=$!
                \\i=0
                \\while ! grep -q '"capture_flowing":true' "$GBT_STREAM_STATUS" 2>/dev/null; do
                \\  if [ "${FAKE_NO_SOURCE:-0}" = 1 ] && grep -q '"capture_error":"no_capture_source"' "$GBT_STREAM_STATUS" 2>/dev/null; then break; fi
                \\  /bin/sleep 0.05
                \\  i=$((i+1))
                \\  [ "$i" -ge 100 ] && break
                \\done
                \\kill "$r" 2>/dev/null
                \\wait "$r" 2>/dev/null
                \\i=0
                \\while { [ "$(cat "$FAKE_PROFILE_FILE" 2>/dev/null)" != a2dp-sink ] || ! grep -q '"capture_flowing":false' "$GBT_STREAM_STATUS" 2>/dev/null || ! grep -q '"capture_error":null' "$GBT_STREAM_STATUS" 2>/dev/null; } && [ "$i" -lt 100 ]; do
                \\  /bin/sleep 0.05
                \\  i=$((i+1))
                \\done
                \\cat "$FAKE_PROFILE_FILE" 2>/dev/null > "$GBT_STREAM_STATUS.after-profile"
                \\cat "$GBT_STREAM_STATUS" 2>/dev/null > "$GBT_STREAM_STATUS.after-stream"
                \\n=0
                \\while read -r pid; do
                \\  [ -n "$pid" ] || continue
                \\  st=""
                \\  [ -r "/proc/$pid/stat" ] && read -r _ _ st _ < "/proc/$pid/stat" 2>/dev/null
                \\  [ -n "$st" ] && [ "$st" != Z ] && n=$((n+1))
                \\done < "$FAKE_PW_RECORD_PID_FILE" 2>/dev/null
                \\printf '%s\n' "$n" > "$GBT_STREAM_STATUS.after-pw-live"
                \\kill -TERM "$p" 2>/dev/null
                \\wait "$p"
                \\exit $?
            },
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        })
    else if (opts.shared_consumers)
        try std.process.run(arena, io, .{
            .argv = &.{
                "/bin/sh",
                "-c",
                \\/bin/sh packaging/gbt-audio.sh & p=$!
                \\d="$GBT_CAPTURE_DIR"; o="${GBT_STREAM_STATUS}.shared"
                \\mkdir -p "$d"
                \\( while [ ! -p "$GBT_CAPTURE_FIFO" ]; do /bin/sleep 0.01; done; exec cat "$GBT_CAPTURE_FIFO" > "$o.primary" ) & r=$!
                \\( while [ ! -p "$GBT_CAPTURE_FIFO" ]; do /bin/sleep 0.01; done; mkfifo "$d/sub1.fifo" 2>/dev/null; exec 3<>"$d/sub1.fifo"; exec cat <&3 > "$o.sub1" ) & s1=$!
                \\( while [ ! -p "$GBT_CAPTURE_FIFO" ]; do /bin/sleep 0.01; done; mkfifo "$d/sub2.fifo" 2>/dev/null; exec 3<>"$d/sub2.fifo"; exec cat <&3 > "$o.sub2" ) & s2=$!
                \\/bin/sleep 0.5
                \\{ printf 'p:'; dd if=/dev/null of="$GBT_CAPTURE_FIFO" oflag=nonblock bs=1 count=1 2>&1; echo " rc=$?"; printf 's1:'; dd if=/dev/null of="$d/sub1.fifo" oflag=nonblock bs=1 count=1 2>&1; echo " rc=$?"; printf 's2:'; dd if=/dev/null of="$d/sub2.fifo" oflag=nonblock bs=1 count=1 2>&1; echo " rc=$?"; ls -l "$d"; } > "$o.probes" 2>&1
                \\i=0
                \\while { ! grep -q ROOMSPEECH "$o.primary" 2>/dev/null || ! grep -q ROOMSPEECH "$o.sub1" 2>/dev/null || ! grep -q ROOMSPEECH "$o.sub2" 2>/dev/null; } && [ "$i" -lt 200 ]; do
                \\  /bin/sleep 0.05; i=$((i+1))
                \\done
                \\printf 'all=%s\n' "$([ "$i" -lt 200 ] && echo yes || echo no)" > "$o.flags"
                \\# The files get audio as soon as the recorder starts, before the bridge's
                \\# first published capture_flowing:true tick; wait for the observable state
                \\# instead of racing the verify interval.
                \\i=0
                \\while ! grep -q '"capture_flowing":true' "$GBT_STREAM_STATUS" 2>/dev/null && [ "$i" -lt 200 ]; do
                \\  /bin/sleep 0.05; i=$((i+1))
                \\done
                \\kill "$r" 2>/dev/null; wait "$r" 2>/dev/null
                \\bm=$(stat -c %y "$GBT_STREAM_STATUS" 2>/dev/null)
                \\b1=$(wc -c < "$o.sub1" 2>/dev/null || echo 0); b2=$(wc -c < "$o.sub2" 2>/dev/null || echo 0)
                \\i=0
                \\while { [ "$(stat -c %y "$GBT_STREAM_STATUS" 2>/dev/null)" = "$bm" ] || [ "$(wc -c < "$o.sub1" 2>/dev/null || echo 0)" -le "$b1" ] || [ "$(wc -c < "$o.sub2" 2>/dev/null || echo 0)" -le "$b2" ]; } && [ "$i" -lt 100 ]; do
                \\  /bin/sleep 0.05; i=$((i+1))
                \\done
                \\a1=$(wc -c < "$o.sub1" 2>/dev/null || echo 0); a2=$(wc -c < "$o.sub2" 2>/dev/null || echo 0)
                \\printf 'primary_closed=%s\n' "$([ "$a1" -gt "$b1" ] && [ "$a2" -gt "$b2" ] && grep -q '"capture_flowing":true' "$GBT_STREAM_STATUS" && echo yes || echo no)" >> "$o.flags"
                \\kill -9 "$s1" 2>/dev/null; wait "$s1" 2>/dev/null
                \\b2=$(wc -c < "$o.sub2" 2>/dev/null || echo 0)
                \\i=0
                \\while [ "$(wc -c < "$o.sub2" 2>/dev/null || echo 0)" -le "$b2" ] && [ "$i" -lt 100 ]; do
                \\  /bin/sleep 0.05; i=$((i+1))
                \\done
                \\a2=$(wc -c < "$o.sub2" 2>/dev/null || echo 0)
                \\printf 'one_killed=%s\n' "$([ "$a2" -gt "$b2" ] && grep -q '"capture_flowing":true' "$GBT_STREAM_STATUS" && echo yes || echo no)" >> "$o.flags"
                \\# A fresh reader on the killed subscriber's FIFO name must receive audio.
                \\b1=$(wc -c < "$o.sub1" 2>/dev/null || echo 0)
                \\( exec 3<>"$d/sub1.fifo"; exec cat <&3 >> "$o.sub1" ) & s1b=$!
                \\i=0
                \\while [ "$(wc -c < "$o.sub1" 2>/dev/null || echo 0)" -le "$b1" ] && [ "$i" -lt 60 ]; do
                \\  /bin/sleep 0.05; i=$((i+1))
                \\done
                \\printf 'reattached=%s\n' "$([ "$(wc -c < "$o.sub1" 2>/dev/null || echo 0)" -gt "$b1" ] && echo yes || echo no)" >> "$o.flags"
                \\kill "$s1b" 2>/dev/null; wait "$s1b" 2>/dev/null
                \\kill "$s2" 2>/dev/null; wait "$s2" 2>/dev/null
                \\i=0
                \\while { [ "$(cat "$FAKE_PROFILE_FILE" 2>/dev/null)" != "a2dp-sink" ] || ! grep -q '"capture_flowing":false' "$GBT_STREAM_STATUS" 2>/dev/null; } && [ "$i" -lt 100 ]; do
                \\  /bin/sleep 0.05; i=$((i+1))
                \\done
                \\cat "$FAKE_PROFILE_FILE" 2>/dev/null > "$o.after_profile"
                \\cat "$GBT_STREAM_STATUS" 2>/dev/null > "$o.after_stream"
                \\cat "$TMPDIR"/gbt-capture-err.* 2>/dev/null > "$o.ca"
                \\kill -TERM "$p" 2>/dev/null; wait "$p"; rc=$?
                \\exit $rc
            },
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(25), .clock = .awake } },
        })
    else if (opts.stale_subscribers)
        try std.process.run(arena, io, .{
            .argv = &.{
                "/bin/sh",
                "-c",
                \\/bin/sh packaging/gbt-audio.sh & p=$!
                \\d="$GBT_CAPTURE_DIR"; o="${GBT_STREAM_STATUS}.stale"
                \\mkdir -p "$d"
                \\mkfifo "$d/keep.fifo" 2>/dev/null
                \\( exec 3<>"$d/keep.fifo"; exec cat <&3 > "$o.keep" ) & keep=$!
                \\i=0
                \\while ! grep -q '"capture_flowing":true' "$GBT_STREAM_STATUS" 2>/dev/null && [ "$i" -lt 100 ]; do
                \\  /bin/sleep 0.05; i=$((i+1))
                \\done
                \\n=1; got=0
                \\while [ "$n" -le 34 ]; do
                \\  f="$d/sub$n.fifo"; mkfifo "$f" 2>/dev/null
                \\  ( exec 3<>"$f"; exec cat <&3 > "$o.sub$n" ) & s=$!
                \\  j=0
                \\  while [ ! -s "$o.sub$n" ] && [ "$j" -lt 40 ]; do /bin/sleep 0.05; j=$((j+1)); done
                \\  [ -s "$o.sub$n" ] && got=$((got + 1))
                \\  kill -9 "$s" 2>/dev/null; wait "$s" 2>/dev/null
                \\  n=$((n + 1))
                \\done
                \\f="$d/sub35.fifo"; mkfifo "$f" 2>/dev/null
                \\( exec 3<>"$f"; exec cat <&3 > "$o.final" ) & sf=$!
                \\j=0
                \\while [ ! -s "$o.final" ] && [ "$j" -lt 40 ]; do /bin/sleep 0.05; j=$((j+1)); done
                \\printf 'got=%s\nfresh=%s\n' "$got" "$([ -s "$o.final" ] && echo yes || echo no)" > "$o.flags"
                \\kill "$sf" 2>/dev/null; wait "$sf" 2>/dev/null
                \\kill "$keep" 2>/dev/null; wait "$keep" 2>/dev/null
                \\kill -TERM "$p" 2>/dev/null; wait "$p"
                \\exit $?
            },
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(25), .clock = .awake } },
        })
    else if (opts.listener_cycle)
        try std.process.run(arena, io, .{
            .argv = &.{
                "/bin/sh",
                "-c",
                \\/bin/sh packaging/gbt-audio.sh & p=$!
                \\( while [ ! -p "$GBT_CAPTURE_FIFO" ]; do /bin/sleep 0.01; done
                \\  i=0
                \\  while [ "$i" -lt 4 ]; do
                \\    exec 3< "$GBT_CAPTURE_FIFO"
                \\    /bin/sleep 0.5
                \\    exec 3<&-
                \\    /bin/sleep 0.4
                \\    i=$((i+1))
                \\  done
                \\  kill -TERM "$p" 2>/dev/null ) & r=$!
                \\wait $p; rc=$?
                \\kill "$r" 2>/dev/null; wait "$r" 2>/dev/null; exit $rc
            },
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
        })
    else if (opts.listener or opts.listener_reattach)
        try std.process.run(arena, io, .{
            .argv = &.{
                "/bin/sh", "-c",
                if (opts.listener_reattach)
                    "/bin/sh packaging/gbt-audio.sh & b=$!; ( while [ ! -p \"$GBT_CAPTURE_FIFO\" ]; do /bin/sleep 0.01; done; while :; do cat \"$GBT_CAPTURE_FIFO\" >> \"$FAKE_LISTENER_OUT\"; if [ ! -f \"$FAKE_STOP_MARKER\" ]; then printf '\\nEOF\\n' >> \"$FAKE_LISTENER_OUT\"; fi; /bin/sleep 0.1; done ) & r=$!; wait $b; rc=$?; kill $r 2>/dev/null; wait $r; exit $rc"
                else
                    "( while [ ! -p \"$GBT_CAPTURE_FIFO\" ]; do /bin/sleep 0.01; done; exec cat \"$GBT_CAPTURE_FIFO\" > \"$FAKE_LISTENER_OUT\" ) & r=$!; /bin/sh packaging/gbt-audio.sh; rc=$?; wait $r; exit $rc",
            },
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(45), .clock = .awake } },
        })
    else
        try std.process.run(arena, io, .{
            .argv = base_argv,
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        });
    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => 255,
    };
    var stray: []const u8 = "";
    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.indexOf(u8, entry.name, ".tmp.") != null) stray = try arena.dupe(u8, entry.name);
    }
    return .{
        .out = result.stdout,
        .log = tmp.dir.readFileAlloc(io, "log", arena, .limited(1 << 20)) catch "",
        .state = tmp.dir.readFileAlloc(io, "state", arena, .limited(1 << 20)) catch "",
        .sleep_log = tmp.dir.readFileAlloc(io, "sleep-log", arena, .limited(1 << 20)) catch "",
        .volume = tmp.dir.readFileAlloc(io, "sink-volume", arena, .limited(1 << 20)) catch "",
        .stream = tmp.dir.readFileAlloc(io, "stream-status", arena, .limited(1 << 20)) catch "",
        .listener = tmp.dir.readFileAlloc(io, "listener", arena, .limited(1 << 20)) catch "",
        .stray = stray,
        .profile = tmp.dir.readFileAlloc(io, "profile", arena, .limited(1 << 20)) catch "",
        .old_dead = tmp.dir.readFileAlloc(io, "stream-status.old-dead", arena, .limited(1 << 20)) catch "",
        .old_subshell = tmp.dir.readFileAlloc(io, "stream-status.old-subshell", arena, .limited(1 << 20)) catch "",
        .old_alive = tmp.dir.readFileAlloc(io, "stream-status.old-alive", arena, .limited(1 << 20)) catch "",
        .pw_live = tmp.dir.readFileAlloc(io, "stream-status.pw-live", arena, .limited(1 << 20)) catch "",
        .after_profile = tmp.dir.readFileAlloc(io, "stream-status.after-profile", arena, .limited(1 << 20)) catch "",
        .after_stream = tmp.dir.readFileAlloc(io, "stream-status.after-stream", arena, .limited(1 << 20)) catch "",
        .after_pw_live = tmp.dir.readFileAlloc(io, "stream-status.after-pw-live", arena, .limited(1 << 20)) catch "",
        .probe = tmp.dir.readFileAlloc(io, "probe", arena, .limited(1 << 20)) catch "",
        .shared_primary = tmp.dir.readFileAlloc(io, "stream-status.shared.primary", arena, .limited(1 << 20)) catch "",
        .shared_sub1 = tmp.dir.readFileAlloc(io, "stream-status.shared.sub1", arena, .limited(1 << 20)) catch "",
        .shared_sub2 = tmp.dir.readFileAlloc(io, "stream-status.shared.sub2", arena, .limited(1 << 20)) catch "",
        .shared_flags = tmp.dir.readFileAlloc(io, "stream-status.shared.flags", arena, .limited(1 << 20)) catch "",
        .shared_after_profile = tmp.dir.readFileAlloc(io, "stream-status.shared.after_profile", arena, .limited(1 << 20)) catch "",
        .shared_after_stream = tmp.dir.readFileAlloc(io, "stream-status.shared.after_stream", arena, .limited(1 << 20)) catch "",
        .shared_ca = tmp.dir.readFileAlloc(io, "stream-status.shared.ca", arena, .limited(1 << 20)) catch "",
        .shared_probes = tmp.dir.readFileAlloc(io, "stream-status.shared.probes", arena, .limited(1 << 20)) catch "",
        .stale_flags = tmp.dir.readFileAlloc(io, "stream-status.stale.flags", arena, .limited(1 << 20)) catch "",
        .code = code,
    };
}

test "default-sink fallback is moved to the speaker sink and logged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{});
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream landed on another sink; moving it to the speaker") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream linked to the speaker sink") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 60%") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "aa_bb") == null);

    try std.testing.expect(std.mem.find(u8, f.log, "move-sink-input 99 3735") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "set-sink-volume bluez_output.aa_bb_cc_dd_ee_ff.1 60%") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "default-sink") == null);

    try std.testing.expectEqualStrings("99 3735\n", f.state);
}

test "gbt-audio prints usage and exits on any argument without starting a bridge" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "--help", "stream-status" }) |arg| {
        const f = try runBridge(arena, .{ .args = &.{arg} });
        try std.testing.expectEqual(@as(u8, 3), f.code);
        try std.testing.expectEqualStrings(
            "usage: gbt-audio (takes no arguments; runs the hub audio bridge)\n",
            f.out,
        );
        try std.testing.expectEqualStrings("", f.log);
        try std.testing.expectEqualStrings("", f.stream);
    }
}

test "a stream that cannot be moved is restarted, never reported linked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{ .fail_move = true });
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream landed on another sink; moving it to the speaker") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream not on the speaker sink; restarting") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream linked to the speaker sink") == null);
    try std.testing.expectEqualStrings("99 48\n", f.state);
}

test "a profile switch mid-stream moves the fallen-back stream when the speaker sink returns" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{ .profile_switch = true });
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream linked to the speaker sink") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink lost; waiting for it to return") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream left the speaker sink; moving it back") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream not on the speaker sink; restarting") == null);
    try std.testing.expect(std.mem.find(u8, f.out, "aa_bb") == null);
    try std.testing.expect(std.mem.find(u8, f.log, "move-sink-input 99 3736") != null);
    try std.testing.expectEqualStrings("99 3736\n", f.state);
}

test "a vanished sink-input with a player that ignores TERM is killed and restarted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .play_ignore_term = true,
        .vanish_at_tick = 2,
        .link_word = "not-connected\n",
    });
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream sink-input vanished; restarting") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: playback stopped; retrying") != null);
    try std.testing.expect(std.mem.find(u8, f.stream, "\"error\":\"stream_vanished\"") != null);
    try std.testing.expectEqual(@as(u8, 0), f.code);
}

test "a malformed or zero verify interval falls back to one second" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "abc", "0", "-1", "", "1.2.3", " ", "0.0001", "0.05" }) |bad| {
        const f = try runBridge(arena, .{ .verify_interval = bad });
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

    const f = try runBridge(arena, .{ .volume_text = " \t35\r\n" });
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 35%") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "set-sink-volume bluez_output.aa_bb_cc_dd_ee_ff.1 35%") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "volume 100%") == null);
    try std.testing.expectEqualStrings("35\n", f.volume);
}

test "a changed volume survives a forced pipeline restart" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{ .fail_move = true, .volume_text = "35\n", .restart_change = "25\n" });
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
        const f = try runBridge(arena, .{ .volume_text = bad });
        try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 60%") != null);
        try std.testing.expectEqualStrings("60\n", f.volume);
    }
}

test "reconnect reapplies the persisted volume to the new speaker sink" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{ .volume_text = "35\n", .reconnect = true });
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 35%") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink lost; waiting for it to return") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream left the speaker sink; moving it back") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: volume changed; volume 35%") != null);
    try std.testing.expect(std.mem.count(u8, f.log, "set-sink-volume ") >= 2);
    try std.testing.expectEqualStrings("35\n", f.volume);
    try std.testing.expectEqualStrings("99 3736\n", f.state);
}

test "a failed volume set is retried until the sink matches the desired level" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{ .volume_text = "35\n", .fail_set = true });
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 100%") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: volume changed; volume 100%") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: volume changed; volume 35%") != null);
    try std.testing.expect(std.mem.count(u8, f.log, "set-sink-volume ") >= 3);
    try std.testing.expectEqualStrings("35\n", f.volume);
}

const StreamStatus = struct {
    written: i64,
    link: []const u8,
    link_fresh: bool,
    speaker_sink: ?[]const u8 = null,
    stream_sink: ?[]const u8 = null,
    linked: bool,
    flowing: bool,
    volume: ?u8 = null,
    @"error": ?[]const u8 = null,
    capture_device: ?[]const u8 = null,
    capture_target: ?[]const u8 = null,
    capture_flowing: bool = false,
    capture_error: ?[]const u8 = null,
    capture_rms: ?u32 = null,
    capture_nonzero_share: ?u32 = null,
    card_profile: ?[]const u8 = null,
    a2dp_sink_available: ?bool = null,
};

fn parseStream(arena: std.mem.Allocator, text: []const u8) !StreamStatus {
    return std.json.parseFromSliceLeaky(StreamStatus, arena, text, .{ .ignore_unknown_fields = true });
}

test "stream status reports the linked route, flowing state and fresh write time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{ .link_word = "connected\n", .volume_text = "35\n", .stop_after_ticks = 2 });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqualStrings("connected", st.link);
    try std.testing.expect(st.link_fresh);
    try std.testing.expectEqualStrings("3735", st.speaker_sink.?);
    try std.testing.expectEqualStrings("3735", st.stream_sink.?);
    try std.testing.expect(st.linked);
    try std.testing.expect(st.flowing);
    try std.testing.expectEqual(@as(?u8, 35), st.volume);
    try std.testing.expectEqual(@as(?[]const u8, null), st.@"error");
    try std.testing.expectEqualStrings("a2dp-sink", st.card_profile.?);
    try std.testing.expectEqual(@as(?bool, true), st.a2dp_sink_available);
    const now_ns = std.Io.Timestamp.now(std.testing.io, .real).nanoseconds;
    const now: i64 = @intCast(@divTrunc(now_ns, std.time.ns_per_s));
    try std.testing.expect(st.written <= now and now - st.written <= 30);
    try std.testing.expect(std.mem.find(u8, f.stream, "aa_bb") == null);
    try std.testing.expect(std.mem.find(u8, f.log, "netaudio receive 0.0.0.0 47990 ") != null);
    try std.testing.expectEqualStrings("", f.stray);
    try std.testing.expect(std.mem.endsWith(u8, f.stream, "}\n"));
    try std.testing.expect(std.mem.count(u8, f.stream, "\n") == 1);
}

test "stream status is not flowing for a stale or not-connected link" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { word: ?[]const u8, stale: bool, link: []const u8, fresh: bool }{
        .{ .word = "not-connected\n", .stale = false, .link = "not-connected", .fresh = true },
        .{ .word = "connected\n", .stale = true, .link = "connected", .fresh = false },
        .{ .word = null, .stale = false, .link = "unknown", .fresh = false },
    };
    for (cases) |c| {
        const f = try runBridge(arena, .{ .link_word = c.word, .link_stale = c.stale, .stop_after_ticks = 2 });
        const st = try parseStream(arena, f.stream);
        try std.testing.expectEqualStrings(c.link, st.link);
        try std.testing.expectEqual(c.fresh, st.link_fresh);
        try std.testing.expect(st.linked);
        try std.testing.expect(!st.flowing);
    }
}

test "stream status never claims a healthy route when the move to the speaker fails" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{ .fail_move = true, .link_word = "connected\n" });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqualStrings("3735", st.speaker_sink.?);
    try std.testing.expect(!st.linked);
    try std.testing.expect(!st.flowing);
    try std.testing.expectEqualStrings("move_failed", st.@"error".?);
    try std.testing.expect(std.mem.find(u8, f.stream, "\"linked\":true") == null);
    try std.testing.expect(std.mem.find(u8, f.stream, "\"flowing\":true") == null);
}

test "stream status shows the actual sink and refuses a healthy route when the speaker sink is lost" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .profile_switch = true,
        .link_word = "connected\n",
        .stop_after_ticks = 3,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqual(@as(?[]const u8, null), st.speaker_sink);
    try std.testing.expectEqualStrings("48", st.stream_sink.?);
    try std.testing.expect(!st.linked);
    try std.testing.expect(!st.flowing);
    try std.testing.expectEqualStrings("no_speaker_sink", st.@"error".?);
}

test "stream status treats non-numeric sink and input ids as absent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{ .lying_sink_id = true, .link_word = "connected\n" });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqual(@as(?[]const u8, null), st.speaker_sink);
    try std.testing.expectEqual(@as(?[]const u8, null), st.stream_sink);
    try std.testing.expect(!st.linked);
    try std.testing.expect(!st.flowing);
    try std.testing.expectEqualStrings("no_speaker_sink", st.@"error".?);
    try std.testing.expect(std.mem.find(u8, f.stream, "\"linked\":true") == null);
    try std.testing.expect(std.mem.find(u8, f.stream, "\"flowing\":true") == null);
}

test "stream status ignores an out-of-range volume readback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .get_volume = "999",
        .link_word = "connected\n",
        .stop_after_ticks = 2,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expect(st.linked);
    try std.testing.expect(st.flowing);
    try std.testing.expectEqual(@as(?u8, null), st.volume);
    try std.testing.expectEqual(@as(?[]const u8, null), st.@"error");
    try std.testing.expect(std.mem.find(u8, f.stream, "\"volume\":null") != null);
}

test "stream status names the card profile and reports when a2dp-sink is unavailable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hfp = try runBridge(arena, .{
        .hfp_only = true,
        .link_word = "connected\n",
        .stop_after_ticks = 2,
    });
    const sh = try parseStream(arena, hfp.stream);
    try std.testing.expectEqualStrings("headset-head-unit-cvsd", sh.card_profile.?);
    try std.testing.expectEqual(@as(?bool, false), sh.a2dp_sink_available);
    try std.testing.expect(sh.linked);
    try std.testing.expect(sh.flowing);

    const unreadable = try runBridge(arena, .{
        .card_profile_unreadable = true,
        .link_word = "connected\n",
        .stop_after_ticks = 2,
    });
    const su = try parseStream(arena, unreadable.stream);
    try std.testing.expectEqual(@as(?[]const u8, null), su.card_profile);
    try std.testing.expectEqual(@as(?bool, null), su.a2dp_sink_available);

    // A card block cut after Profiles: with no Active Profile: line is truncated, not HFP-only.
    const truncated = try runBridge(arena, .{
        .card_truncated = true,
        .link_word = "connected\n",
        .stop_after_ticks = 2,
    });
    const st = try parseStream(arena, truncated.stream);
    try std.testing.expectEqual(@as(?[]const u8, null), st.card_profile);
    try std.testing.expectEqual(@as(?bool, null), st.a2dp_sink_available);

    // The bonded card ends without Active Profile:; a later card's Active Profile must not leak.
    const other = try runBridge(arena, .{
        .card_other_active = true,
        .link_word = "connected\n",
        .stop_after_ticks = 2,
    });
    const so = try parseStream(arena, other.stream);
    try std.testing.expectEqual(@as(?[]const u8, null), so.card_profile);
    try std.testing.expectEqual(@as(?bool, true), so.a2dp_sink_available);
}

test "capture listener receives room audio and status publishes the capture target" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{ .listener = true, .link_word = "connected\n", .stop_after_ticks = 5 });
    const st = try parseStream(arena, f.stream);
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
    try std.testing.expectEqualStrings("41", st.capture_device.?);
    try std.testing.expect(std.mem.endsWith(u8, st.capture_target.?, "capture.fifo"));
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqualStrings("headset-head-unit-cvsd", st.card_profile.?);
    try std.testing.expectEqual(@as(?bool, true), st.a2dp_sink_available);
    try std.testing.expect(std.mem.find(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "pw-record --target=bluez_input.aa_bb_cc_dd_ee_ff.1 --rate 16000 --channels 1 --format s16 -") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "aa_bb") == null);
    try std.testing.expectEqualStrings("", f.stray);
}

test "capture selects and reports the default CVSD profile and honors the override" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{ .listener = true, .link_word = "connected\n", .stop_after_ticks = 5 });
    const st = try parseStream(arena, f.stream);
    try std.testing.expect(std.mem.find(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: capture profile headset-head-unit-cvsd selected") != null);
    try std.testing.expectEqualStrings("headset-head-unit-cvsd", st.card_profile.?);
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);

    const o = try runBridge(arena, .{
        .listener = true,
        .link_word = "connected\n",
        .stop_after_ticks = 5,
        .capture_profile = "headset-head-unit-msbc",
    });
    const so = try parseStream(arena, o.stream);
    try std.testing.expect(std.mem.find(u8, o.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-msbc") != null);
    try std.testing.expect(std.mem.find(u8, o.out, "audio: capture profile headset-head-unit-msbc selected") != null);
    try std.testing.expectEqualStrings("headset-head-unit-msbc", so.card_profile.?);
    try std.testing.expect(std.mem.find(u8, o.listener, "ROOMSPEECH") != null);
}

test "capture status reports content level, silent mic and stale reads honestly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A fresh meter reading while capture flows: room audio has a nonzero RMS and share.
    const live = try runBridge(arena, .{
        .listener = true,
        .link_word = "connected\n",
        .stop_after_ticks = 5,
        .meter_rms = "412",
        .meter_share = "73",
    });
    const st = try parseStream(arena, live.stream);
    try std.testing.expect(std.mem.find(u8, live.listener, "ROOMSPEECH") != null);
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqual(@as(?u32, 412), st.capture_rms);
    try std.testing.expectEqual(@as(?u32, 73), st.capture_nonzero_share);
    try std.testing.expect(std.mem.find(u8, live.log, "netaudio meter ") != null);

    // The microphone pipeline can be flowing while the samples are digital silence; the level
    // must show zero instead of hiding behind capture_flowing true.
    const silent = try runBridge(arena, .{
        .listener = true,
        .link_word = "connected\n",
        .stop_after_ticks = 5,
        .meter_rms = "0",
        .meter_share = "0",
    });
    const ss = try parseStream(arena, silent.stream);
    try std.testing.expect(ss.capture_flowing);
    try std.testing.expectEqual(@as(?u32, 0), ss.capture_rms);
    try std.testing.expectEqual(@as(?u32, 0), ss.capture_nonzero_share);

    // A stale level file is UNKNOWN (null), even while capture flows.
    const stale = try runBridge(arena, .{
        .listener = true,
        .link_word = "connected\n",
        .stop_after_ticks = 5,
        .meter_rms = "412",
        .meter_share = "73",
        .meter_stale = true,
    });
    const so = try parseStream(arena, stale.stream);
    try std.testing.expect(so.capture_flowing);
    try std.testing.expectEqual(@as(?u32, null), so.capture_rms);
    try std.testing.expectEqual(@as(?u32, null), so.capture_nonzero_share);

    // Idle capture has no content reading.
    const idle = try runBridge(arena, .{ .link_word = "connected\n", .stop_after_ticks = 2 });
    const si = try parseStream(arena, idle.stream);
    try std.testing.expect(!si.capture_flowing);
    try std.testing.expectEqual(@as(?u32, null), si.capture_rms);
    try std.testing.expectEqual(@as(?u32, null), si.capture_nonzero_share);
}

test "capture status ignores a malformed level file and keeps the bridge alive" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Dash aborts the whole bridge on an octal-looking timestamp or overflowing integer in
    // arithmetic; every malformed level must instead read null while capture keeps flowing.
    const malformed = [_]struct {
        time: ?[]const u8 = null,
        rms: []const u8 = "412",
        share: []const u8 = "73",
    }{
        .{ .time = "08" },
        .{ .time = "999999999999999999999999" },
        .{ .rms = "08" },
        .{ .rms = "99999999999999999999" },
        .{ .share = "99999999999999999999" },
    };
    for (malformed) |c| {
        const f = try runBridge(arena, .{
            .listener = true,
            .link_word = "connected\n",
            .stop_after_ticks = 5,
            .meter_rms = c.rms,
            .meter_share = c.share,
            .meter_time = c.time,
        });
        try std.testing.expectEqual(@as(u8, 0), f.code);
        const st = try parseStream(arena, f.stream);
        try std.testing.expect(st.capture_flowing);
        try std.testing.expectEqual(@as(?u32, null), st.capture_rms);
        try std.testing.expectEqual(@as(?u32, null), st.capture_nonzero_share);
        try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
    }
}

test "mono HFP sink volume is read and reported during capture" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .listener = true,
        .link_word = "connected\n",
        .volume_text = "80\n",
        .stop_after_ticks = 6,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink found; volume 80%") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "volume UNKNOWN") == null);
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqualStrings("41", st.capture_device.?);
    try std.testing.expectEqual(@as(?u8, 80), st.volume);
}

test "capture keeps flowing and playback relinks across sink loss and reconnect" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .listener = true,
        .reconnect = true,
        .link_word = "connected\n",
        .stop_after_ticks = 7,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: speaker sink lost; waiting for it to return") != null);
    try std.testing.expect(std.mem.find(u8, f.out, "audio: stream linked to the speaker sink") != null);
    try std.testing.expect(std.mem.find(u8, f.log, "move-sink-input 99 3736") != null);
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqualStrings("41", st.capture_device.?);
    try std.testing.expectEqualStrings("3736", st.speaker_sink.?);
    try std.testing.expectEqualStrings("3736", st.stream_sink.?);
    try std.testing.expect(st.linked);
    try std.testing.expect(st.flowing);
    try std.testing.expect(std.mem.find(u8, f.out, "aa_bb") == null);
}

test "capture status reports a failed pipeline or missing source, never flowing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const failed = try runBridge(arena, .{
        .listener = true,
        .capture_fail = true,
        .link_word = "connected\n",
        .stop_after_ticks = 4,
    });
    const sf = try parseStream(arena, failed.stream);
    try std.testing.expectEqualStrings("41", sf.capture_device.?);
    try std.testing.expect(!sf.capture_flowing);
    try std.testing.expectEqualStrings("capture_failed", sf.capture_error.?);

    const missing = try runBridge(arena, .{
        .listener = true,
        .no_source = true,
        .link_word = "connected\n",
        .stop_after_ticks = 4,
    });
    const sm = try parseStream(arena, missing.stream);
    try std.testing.expectEqual(@as(?[]const u8, null), sm.capture_device);
    try std.testing.expect(!sm.capture_flowing);
    try std.testing.expectEqualStrings("no_capture_source", sm.capture_error.?);
    try std.testing.expect(std.mem.endsWith(u8, sm.capture_target.?, "capture.fifo"));
}

test "capture listener closing before pw-record starts restores playback and never flows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .early_close = true,
        .link_word = "connected\n",
        .stop_after_ticks = 5,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expect(!st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqualStrings("a2dp-sink\n", f.profile);
}

test "capture listener closing before recording starts restores playback after an earlier restore" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The card starts on capture (left by kill -9); the bridge restores a2dp-sink at startup,
    // then a listener attaches long enough for the bridge to select capture, then closes before
    // recording starts. The startup restore's bound must not strand the card on capture.
    const f = try runBridge(arena, .{
        .restore_then_early_close = true,
        .no_source = true,
        .link_word = "connected\n",
        .stop_after_ticks = 10,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expect(!st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqualStrings("a2dp-sink\n", f.profile);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
}

test "kill -9 during capture then restart reaps the orphan and restores playback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .crash_restart = true,
        .link_word = "connected\n",
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqualStrings("1\n", f.old_subshell);
    try std.testing.expectEqualStrings("1\n", f.old_alive);
    try std.testing.expectEqualStrings("1\n", f.old_dead);
    try std.testing.expectEqualStrings("0\n", f.pw_live);
    try std.testing.expectEqualStrings("a2dp-sink\n", f.profile);
    try std.testing.expect(!st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqualStrings("3735", st.speaker_sink.?);
    try std.testing.expectEqualStrings("3735", st.stream_sink.?);
    try std.testing.expect(st.linked);
    try std.testing.expect(std.mem.find(u8, f.out, "aa_bb") == null);
}

test "kill -9 during capture with a recorder that ignores TERM then restart reaps the orphan and restores playback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .crash_restart = true,
        .pw_record_stubborn = true,
        .pw_record_ignore_term = true,
        .link_word = "connected\n",
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqualStrings("1\n", f.old_subshell);
    try std.testing.expectEqualStrings("1\n", f.old_alive);
    try std.testing.expectEqualStrings("1\n", f.old_dead);
    try std.testing.expectEqualStrings("0\n", f.pw_live);
    try std.testing.expectEqualStrings("a2dp-sink\n", f.profile);
    try std.testing.expect(!st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqualStrings("3735", st.speaker_sink.?);
    try std.testing.expectEqualStrings("3735", st.stream_sink.?);
    try std.testing.expect(st.linked);
}

test "capture profile restore tries once when the card profile is unreadable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .card_profile_unreadable = true,
        .link_word = "connected\n",
        .stop_after_ticks = 4,
    });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile"));
    try std.testing.expect(std.mem.find(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out, "capture profile restored"));
    try std.testing.expectEqualStrings("a2dp-sink\n", f.profile);
}

test "capture waiter churn against a missing card does not repeat blind restores or logs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Replays the 2026-12-24 14:51Z live state: speaker off, BlueZ card gone, and a
    // listener that keeps reopening the FIFO and closing before recording starts. The
    // blind playback restore is bounded per bridge start, not per empty waiter exit.
    const f = try runBridge(arena, .{
        .listener_cycle = true,
        .card_missing = true,
        .link_word = "connected\n",
    });
    try std.testing.expectEqual(@as(u8, 0), f.code);
    // The listener cycled several times and each open tried the capture profile.
    try std.testing.expect(std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd") >= 2);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out, "capture profile restore failed; profile unreadable, not retrying"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.out, "capture profile restore failed; retrying"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.out, "capture profile restored to a2dp-sink"));
}

test "capture listener closing mid-capture restores playback with unreadable card profile" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .mid_close = true,
        .card_profile_unreadable = true,
        .link_word = "connected\n",
    });
    try std.testing.expectEqualStrings("a2dp-sink\n", f.after_profile);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.out, "capture profile restored to a2dp-sink"));
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
}

fn dumpMidClose(f: Fixture) void {
    std.debug.print(
        "\nmid-close debug: after_profile={s} after_pw_live={s} after_stream={s}\nout:\n{s}\nlog:\n{s}\nsleep:\n{s}\n",
        .{ f.after_profile, f.after_pw_live, f.after_stream, f.out, f.log, f.sleep_log },
    );
}

test "capture listener closing without any flow restores playback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .mid_close = true,
        .no_source = true,
        .link_word = "connected\n",
    });
    const st = try parseStream(arena, f.after_stream);
    if (!std.mem.eql(u8, f.after_profile, "a2dp-sink\n")) dumpMidClose(f);
    try std.testing.expectEqualStrings("a2dp-sink\n", f.after_profile);
    try std.testing.expect(!st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expect(std.mem.find(u8, f.out, "capture profile restored to a2dp-sink") != null);
}

test "capture listener closing mid-capture stops a recorder that ignores EPIPE and restores playback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .mid_close = true,
        .pw_record_stubborn = true,
        .link_word = "connected\n",
    });
    const st = try parseStream(arena, f.after_stream);
    if (!std.mem.eql(u8, f.after_profile, "a2dp-sink\n")) dumpMidClose(f);
    try std.testing.expectEqualStrings("a2dp-sink\n", f.after_profile);
    try std.testing.expectEqualStrings("0\n", f.after_pw_live);
    try std.testing.expect(!st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expect(std.mem.find(u8, f.out, "capture listener disconnected; restoring playback profile") != null);
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, f.listener, 0) == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
}

test "capture listener closing mid-capture kills a recorder that ignores TERM and restores playback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .mid_close = true,
        .pw_record_stubborn = true,
        .pw_record_ignore_term = true,
        .link_word = "connected\n",
    });
    const st = try parseStream(arena, f.after_stream);
    if (!std.mem.eql(u8, f.after_profile, "a2dp-sink\n")) dumpMidClose(f);
    try std.testing.expectEqualStrings("a2dp-sink\n", f.after_profile);
    try std.testing.expectEqualStrings("0\n", f.after_pw_live);
    try std.testing.expect(!st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expect(std.mem.find(u8, f.out, "capture listener disconnected; restoring playback profile") != null);
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, f.listener, 0) == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
}

test "kill -9 restart tries once to restore an unreadable card profile" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .crash_restart = true,
        .card_profile_unreadable = true,
        .link_word = "connected\n",
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqualStrings("1\n", f.old_dead);
    try std.testing.expectEqualStrings("0\n", f.pw_live);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expectEqualStrings("a2dp-sink\n", f.profile);
    try std.testing.expect(!st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expect(st.linked);
}

test "mid-session capture source id change keeps the listener attached" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .listener_reattach = true,
        .link_word = "connected\n",
        .stop_after_ticks = 22,
        .source_id_flip = 6,
    });
    const st = try parseStream(arena, f.stream);
    // One profile switch for the session; never restore playback while the listener is open.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out, "capture profile headset-head-unit-cvsd selected"));
    // No mid-session playback restore; the single a2dp-sink set is the bridge's own cleanup
    // restoring the card when the test stops it.
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.out, "capture profile restored"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.out, "capture listener disconnected"));
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.listener, "EOF"));
    try std.testing.expectEqualStrings("42", st.capture_device.?);
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqualStrings("headset-head-unit-cvsd", st.card_profile.?);
    try std.testing.expect(st.linked);
}

test "mid-session capture source gap keeps the listener attached and resumes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .listener_reattach = true,
        .link_word = "connected\n",
        .stop_after_ticks = 26,
        .source_gap_from = 6,
        .source_gap_to = 8,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out, "capture profile headset-head-unit-cvsd selected"));
    // No mid-session playback restore; the single a2dp-sink set is the bridge's own cleanup
    // restoring the card when the test stops it.
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.out, "capture profile restored"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.out, "capture listener disconnected"));
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.listener, "EOF"));
    try std.testing.expectEqualStrings("41", st.capture_device.?);
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqualStrings("headset-head-unit-cvsd", st.card_profile.?);
    try std.testing.expect(st.linked);
}

test "mid-session source gap during waiter poll restarts the recorder" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The first waiter poll stalls for two seconds while the source disappears for one
    // verify tick and returns; the returned source must start a live recorder, not leave
    // capture reported flowing with a stale capstop and no pw-record. The probe is written
    // on the first verify tick at or after tick 22, and the fake stops the bridge only
    // once the probe exists, so a slow or loaded runner cannot outrun the observation.
    const f = try runBridge(arena, .{
        .listener_reattach = true,
        .link_word = "connected\n",
        .stop_after_ticks = 24,
        .source_gap_from = 2,
        .source_gap_to = 2,
        .waiter_delay = "2.0",
        .probe_at = 22,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expect(std.mem.indexOf(u8, f.probe, "alive=0") == null);
    try std.testing.expect(std.mem.indexOf(u8, f.probe, "alive=") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.probe, "\"capture_flowing\":true") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.out, "capture profile restored"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.out, "capture listener disconnected"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, f.listener, "EOF"));
    try std.testing.expectEqualStrings("41", st.capture_device.?);
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expect(st.linked);
}

test "external card profile reset mid-capture re-selects capture profile" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // BlueZ can reset a bonded card from HFP to a2dp-sink mid-session (a SCO link drop,
    // seen live 2026-12-24 04:16:11Z). The listener is still attached. The bridge must
    // notice the card left the capture profile and re-select it, not stay stuck on
    // no_capture_source with switched_profile still asserted.
    const f = try runBridge(arena, .{
        .listener = true,
        .link_word = "connected\n",
        .stop_after_ticks = 18,
        .external_profile_reset_at = 6,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.out, "capture profile headset-head-unit-cvsd selected"));
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqualStrings("headset-head-unit-cvsd", st.card_profile.?);
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
}

test "external card profile reset with unreadable profile still re-selects capture profile" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Same external reset as the previous test, but `pactl list cards` omits Active
    // Profile after the reset. The source is gone and the profile is unreadable, so the
    // bridge must make a bounded blind set-card-profile attempt and resume capture.
    const f = try runBridge(arena, .{
        .listener = true,
        .link_word = "connected\n",
        .stop_after_ticks = 18,
        .external_profile_reset_at = 6,
        .external_reset_unreadable = true,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, f.out, "capture profile headset-head-unit-cvsd selected"));
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqualStrings("headset-head-unit-cvsd", st.card_profile.?);
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
}

test "capture retries a failed blind profile re-select after unreadable reset" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // One transient pactl failure on the blind re-select must not consume the bounded
    // retry budget: the card is left on a2dp-sink while the listener stays attached.
    const f = try runBridge(arena, .{
        .listener = true,
        .link_word = "connected\n",
        .stop_after_ticks = 24,
        .external_profile_reset_at = 6,
        .external_reset_unreadable = true,
        .fail_blind_reset = true,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
}

test "one capture serves the listener and recordings; closing or killing one keeps the others" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const f = try runBridge(arena, .{
        .shared_consumers = true,
        .link_word = "connected\n",
    });
    if (std.mem.find(u8, f.shared_flags, "all=yes") == null) {
        std.debug.print(
            "\nshared debug: flags={s}\nprimary={s}\nsub1={s}\nsub2={s}\nout:\n{s}\nlog:\n{s}\nstream:\n{s}\nca:\n{s}\nprobes:\n{s}\n",
            .{ f.shared_flags, f.shared_primary, f.shared_sub1, f.shared_sub2, f.out, f.log, f.shared_after_stream, f.shared_ca, f.shared_probes },
        );
    }
    try std.testing.expect(std.mem.find(u8, f.shared_flags, "all=yes") != null);
    try std.testing.expect(std.mem.find(u8, f.shared_flags, "primary_closed=yes") != null);
    try std.testing.expect(std.mem.find(u8, f.shared_flags, "one_killed=yes") != null);
    try std.testing.expect(std.mem.find(u8, f.shared_flags, "reattached=yes") != null);
    try std.testing.expect(std.mem.find(u8, f.shared_primary, "ROOMSPEECH") != null);
    try std.testing.expect(std.mem.find(u8, f.shared_sub1, "ROOMSPEECH") != null);
    try std.testing.expect(std.mem.find(u8, f.shared_sub2, "ROOMSPEECH") != null);
    try std.testing.expectEqualStrings("a2dp-sink\n", f.shared_after_profile);
    const st = try parseStream(arena, f.shared_after_stream);
    try std.testing.expect(!st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expect(std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink") >= 1);
    try std.testing.expect(std.mem.find(u8, f.out, "capture listener disconnected; restoring playback profile") != null);
}

test "stale killed subscriber FIFOs do not exhaust the fanout outlet table" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Each killed subscriber leaves its FIFO file behind. More stale names than
    // outlet slots must not starve a fresh subscriber.
    const f = try runBridge(arena, .{
        .stale_subscribers = true,
        .link_word = "connected\n",
    });
    if (std.mem.find(u8, f.stale_flags, "got=34") == null or std.mem.find(u8, f.stale_flags, "fresh=yes") == null) {
        std.debug.print(
            "\nstale debug: flags={s}\nout:\n{s}\nlog:\n{s}\nstream:\n{s}\nca:\n{s}\n",
            .{ f.stale_flags, f.out, f.log, f.stream, f.shared_ca },
        );
    }
    try std.testing.expect(std.mem.find(u8, f.stale_flags, "got=34") != null);
    try std.testing.expect(std.mem.find(u8, f.stale_flags, "fresh=yes") != null);
}

test "capture re-selects profile on a second unreadable reset in one session" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A second external reset after capture already recovered must get its own bounded
    // blind re-select; a once-per-listener-session flag strands the card forever.
    const f = try runBridge(arena, .{
        .listener = true,
        .link_word = "connected\n",
        .stop_after_ticks = 32,
        .external_profile_reset_at = 6,
        .external_reset2_at = 16,
        .external_reset_unreadable = true,
    });
    const st = try parseStream(arena, f.stream);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF headset-head-unit-cvsd"));
    try std.testing.expect(st.capture_flowing);
    try std.testing.expectEqual(@as(?[]const u8, null), st.capture_error);
    try std.testing.expect(std.mem.find(u8, f.listener, "ROOMSPEECH") != null);
}

test "capture restore does not retry every tick when a2dp-sink is unavailable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Live 2027-01-01 04:27Z: the card is readable on headset-head-unit-cvsd and lists no
    // a2dp-sink profile, so every verify tick tried a restore that cannot succeed and logged
    // "retrying" about once a second. The unavailable restore is bounded to one attempt.
    const f = try runBridge(arena, .{
        .hfp_only = true,
        .link_word = "connected\n",
        .stop_after_ticks = 8,
    });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
    try std.testing.expect(std.mem.count(u8, f.out, "capture profile restore failed; retrying") <= 1);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out, "capture profile restore failed; a2dp-sink unavailable, not retrying"));
}

test "capture restore does not retry every tick when a lying pactl accepts a2dp-sink" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The card stays HFP-only while fake pactl exits 0 on set-card-profile a2dp-sink.
    // A bogus success is not A2DP becoming available, so the restore stays bounded: one
    // call per unavailable period, not one per verify tick.
    const f = try runBridge(arena, .{
        .hfp_only = true,
        .hfp_lie_success = true,
        .link_word = "connected\n",
        .stop_after_ticks = 8,
    });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out, "capture profile restored to a2dp-sink"));
}

test "capture restore stays bounded when a lying pactl accepts a2dp-sink the card still lists" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The card lists a2dp-sink available:yes and stays on the capture profile while fake
    // pactl exits 0 on set-card-profile a2dp-sink. The claimed success must not reset the
    // bound: one call and one log, not one per verify tick.
    const f = try runBridge(arena, .{
        .a2dp_lie_keep_capture = true,
        .link_word = "connected\n",
        .stop_after_ticks = 8,
    });
    try std.testing.expectEqualStrings("headset-head-unit-cvsd\n", f.profile);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.log, "set-card-profile bluez_card.AA_BB_CC_DD_EE_FF a2dp-sink"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, f.out, "capture profile restored to a2dp-sink"));
}
