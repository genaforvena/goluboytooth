# goluboytooth

*"Goluboy" is Russian for light blue.*

Bluetooth that nobody has to think about. The speaker and keyboard belong to the home, not to
whichever computer happened to pair with them last. One always-on box holds the pairings; other
computers reach the devices over the network. Every connection is disposable: anything may be
killed, reset or switched off, and the system comes back without a human.

**State:** the Bose is connected and is Mishe's voice in the house. Mishe's `speaker` role
(tauftauf plant) speaks and acknowledges through the gbt hub with `netaudio send` while
`~/.config/goluboytooth/link-status` says `connected`. **Milestone 1** is the Bose as both Mishe's
mouth and ears: row 4.5 is `verified` in [Acceptance](docs/acceptance.md), because the capture path
is proven by no-radio tests; live HFP speech on this host was heard on 2026-12-21 through
`headset-head-unit-cvsd` (capture RMS
42–675 quiet, listener RMS 50–1000, zero-crossing count 1100–2700, Russian speech transcribed),
while `headset-head-unit-msbc` delivered comfort noise (capture RMS 12–38, nonzero share 97–98%,
listener zero-crossing count ~6200, no speech). The bridge-owned FIFO capture target
`~/.config/goluboytooth/capture.fifo` (s16le mono 16 kHz) selects `headset-head-unit-cvsd` by
default on open (`GBT_CAPTURE_PROFILE` overrides) and restores `a2dp-sink` on close while
playback relinks, and `stream-status` publishes
`capture_device`, `capture_target`, `capture_flowing` and `capture_error`, plus the capture
content level `capture_rms` and `capture_nonzero_share` (null when idle or stale, so a flowing
but digitally silent microphone reads RMS 0), and the card's active
`card_profile` and `a2dp_sink_available` (each null when the card or its profile list cannot be
read; a bridge installed before these fields existed shows neither until `install-hub.sh` and an
audio-unit restart run, see [Deploying](docs/deploy.md#hub-mesh-home)). The breaker attacked
it with early listener closes, `kill -9` of an attached listener and of the bridge mid-capture,
an unreadable card profile, and a recorder that ignores TERM; each defect found was fixed with a
no-radio test, and the final re-attack (all 12 capture tests, three consecutive restarts, a crash
during a close, stale pidfile, mid-capture source loss) found no surviving recorder and restored
`a2dp-sink`. The 2026-12-19 23:35Z probe heard a ~0.5 s transient then digital silence before
the 2026-12-21 codec finding above; switching the card to the HFP profile still drops A2DP
until the audio service relinks. **Milestone 2** is any
Wi-Fi computer playing to the speaker without Bluetooth setup: row 4.1 already carries the UDP
path; row 4.6 is `verified`:
`netaudio.exe` cross-builds, and the readiness wait bounds each attempt by canceling a concurrent
receive at the deadline instead of using a timed UDP receive (which Windows does not support), so
the documented Windows send command can stream; playing from a real Windows PC remains an owner
exercise (row 4.7).

The 24-hour link baseline is recorded in [the report](docs/baseline-report.md). No recording has
been made since 2026-12-17 07:16Z, so the link's history after that is mostly UNKNOWN:
`bluetoothctl info` shows whether it is connected right now, but not how long it has been up. The
connect loop's journal is the one exception: it printed `UNKNOWN (unreachable)` at 2026-12-18
21:11Z and `connected` again at 21:14Z (3 minutes), again `UNKNOWN (unreachable)` at 2026-12-19
09:33Z with `connected` 16 s later, and again `UNKNOWN (unreachable)` at 2026-12-19 21:36Z with
`connected` at 21:41Z (4 m 38 s; the loop was restarted at 21:37Z while the speaker was away, and
the audio service logged the speaker sink lost at 21:36:31Z and the stream linked to it again at
21:41:12Z). The loop restored after each of the three gaps. Live checks: at 2026-12-20 14:00Z
`link-status` said `connected` and was freshly rewritten
(14:00:06Z), `stream-status` reported `linked` and `flowing` on the speaker sink at volume 70 (the
persisted desired volume), the card's active profile was `a2dp-sink`, and the hub's default sink
was unchanged. Rechecked at 22:06Z, 22:51Z, 22:59Z, 23:35Z, 2026-12-21 00:07Z, 02:14Z, 02:50Z,
09:45Z, 17:29Z, 18:06Z, 18:47Z, 19:25Z and 21:31Z: `link-status` was fresh and `connected` (the loop
process alive), `stream-status` was `linked` and `flowing` on the speaker sink at volume 50 (the
persisted desired volume, so it changed since 14:00Z), `capture_flowing` was true, and the default
sink was still unchanged. At 02:50Z the card was on
`headset-head-unit-msbc`, the HFP output sink read 50% on its `mono` channel, and a `cat`
listener with its `pw-record` was attached to `capture.fifo` (not owned by this checkout);
listeners come and go, and the bridge logs each close with `capture listener disconnected;
restoring playback profile` and the `a2dp-sink` restore that follows.

Playback during capture uses the mono HFP output sink. A bounded HFP profile probe at 2026-12-19
23:35Z confirmed the silent capture source and that `gbt-audio` relinks the stream back to the
speaker sink after returning to `a2dp-sink`; the capture gap still hides the link's earlier
history.

Working today, without the speaker: the `btsnoop` and `drops` reports over a recording, the leak
check, network playback from another computer, the speaker capture path, and the connect loop.
Each is described in [Deploying](docs/deploy.md#working-today-without-the-speaker), which also
has the hub install, the client commands (including Windows) and the hardware checks. In short:

- `zig build btsnoop -- FILE...` lists every connect and disconnect with its time and reason code;
  `zig build drops -- FILE...` reports each link's uptime, end reason and the gap before the next.
  No recording is committed (a capture can hold a bonding key); record with `btmon -w FILE.snoop`.
- `tools/leakcheck.sh --staged|--tracked` refuses a device address, a radio capture or a bonding
  key before it reaches git; the pre-commit hook and CI run it.
- Another computer plays to the speaker over the network without knowing it is Bluetooth, with a
  5-second buffer across link gaps. The sender cross-compiles for Windows and macOS.
- The bridge owns the speaker capture path (`~/.config/goluboytooth/capture.fifo`), keeps playback
  on the speaker sink, and publishes link, stream and capture state in `stream-status`. `gbt-audio`
  takes no arguments: any argument (including `--help`) prints usage and exits 3 before starting.
- The connect loop (`goluboytooth`) keeps the configured speaker connected and rewrites
  `link-status` every pass; `goluboytooth --once DEVICES.json [STATUS_FILE]` prints the state
  and exits after one pass (exit 1 if `STATUS_FILE` cannot be written or `DEVICES.json` cannot
  be read or parsed; an unreadable site file leaves `STATUS_FILE` untouched; any argument starting
  with `-` other than `--once` is refused with usage and exit 3). Its history since the capture stopped at 2026-12-17 07:16Z is mostly
  UNKNOWN; the journal shows the link gaps (see State above).

## Tests

`zig build test` runs everything (no radio or speaker needed) and prints nothing on success.
For the count and per-test lines, run `zig test src/root.zig`: it ends with `All N tests passed.`
To run one test, name it with a filter:

```sh
zig test src/root.zig --test-filter "refused connect"
zig test src/root.zig --test-filter btsnoop      # 29 tests: the 28 btsnoop tests plus the root test
```

A filter that matches nothing is not an error: it prints `All 1 tests passed` with only the
root test. Check that the line above names the test you meant. Each documented failure is
replayed by a test whose comment cites it; [Acceptance](docs/acceptance.md#which-test-replays-which-row)
names a test for each row.

`tools/install-hub.sh` installs the connect loop and the audio receiver on the hub; other
computers run `netaudio send HUB_IP 47990` on raw stereo s16le 48 kHz audio.

- [Design](docs/design.md): what we are building and why
- [Acceptance](docs/acceptance.md): what has to be true, row by row
- [Deploying](docs/deploy.md): hub install, clients and hardware checks

Public domain (CC0). Gate: `tools/gate.sh`.
