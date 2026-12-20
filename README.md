# goluboytooth

*"Goluboy" is Russian for light blue.*

Bluetooth that nobody has to think about. The speaker and keyboard belong to the home, not to
whichever computer happened to pair with them last. One always-on box holds the pairings; other
computers reach the devices over the network. Every connection is disposable: anything may be
killed, reset or switched off, and the system comes back without a human.

**State:** the Bose is connected and is Mishe's voice in the house. Mishe's `speaker` role
(tauftauf plant) speaks and acknowledges through the gbt hub with `netaudio send` while
`~/.config/goluboytooth/link-status` says `connected` (rows 4.1–4.4 verified; the Note3 is only
its fallback). **Milestone 1** is the Bose as both Mishe's mouth and ears: row 4.5 is `verified`
in [Acceptance](docs/acceptance.md), because the capture path is proven by no-radio tests; live
HFP speech on this host is still unverified (below), so in practice Mishe's ears remain the
fallback microphone. The
bridge-owned FIFO capture target
`~/.config/goluboytooth/capture.fifo` (s16le mono 16 kHz) selects `headset-head-unit-msbc` on
open and restores `a2dp-sink` on close while playback relinks, and `stream-status` publishes
`capture_device`, `capture_target`, `capture_flowing` and `capture_error`. The attack rounds
covered an early listener close, an attached-listener `kill -9` with orphan reap, and an
unreadable card profile across idle start, `kill -9`, mid-capture close and repeated capture
sessions; the restore is bounded per bridge start and capture end, with a no-radio test for each.
The breaker's last attack on `e549edf` re-ran the early-close, `kill -9`, unreadable-profile
and three-cycle capture/open-close harnesses and confirmed the card returns to `a2dp-sink`,
`capture_flowing` goes false, and audio reaches the listener. Later attacks found two more
defects (probe bytes entering the listener stream, a TERM-ignoring recorder wedging a
mid-capture close) and a reaper race when the bridge is `kill -9`ed during capture; the
builder fixed them through `35ccb5c`, and the breaker's re-attack (all 12 capture tests, the new
stubborn-recorder `kill -9` regression test, three consecutive restarts, a crash during a close,
stale pidfile and mid-capture source loss) found no surviving recorder and restored `a2dp-sink`.
On this host the HFP
source's live speech is still unverified: the 23:35Z probe heard a ~0.5 s transient then digital
silence (both codecs, with and without playback), and the switch drops A2DP until the audio
service relinks. **Milestone 2** is any Wi-Fi computer playing to the speaker without Bluetooth
setup: row 4.1 already carries the UDP path; row 4.6 is `verified`: `netaudio.exe` cross-builds,
and the readiness wait bounds each attempt by canceling a concurrent receive at the deadline
instead of using a timed UDP receive (which Windows does not support), so the documented Windows
send command can stream; playing from a real Windows PC remains an owner exercise (row 4.7).

The 24-hour link baseline is recorded in [the report](docs/baseline-report.md). No recording has
been made since 2026-12-17 07:16Z, so the link's history after that is mostly UNKNOWN:
`bluetoothctl info` shows whether it is connected right now, but not how long it has been up. The
connect loop's journal is the one exception: it printed `UNKNOWN (unreachable)` at 2026-12-18
21:11Z and `connected` again at 21:14Z (3 minutes), again `UNKNOWN (unreachable)` at 2026-12-19
09:33Z with `connected` 16 s later, and again `UNKNOWN (unreachable)` at 2026-12-19 21:36Z with
`connected` at 21:41Z (4 m 38 s; the loop was restarted at 21:37Z while the speaker was away, and
the audio service logged the speaker sink lost at 21:36:31Z and the stream linked to it again at
21:41:12Z). The loop restored after each of the three gaps. Checked 2026-12-20 14:00Z:
`~/.config/goluboytooth/link-status` said `connected` and was freshly rewritten (14:00:06Z),
`stream-status` reported `linked` and `flowing` on the speaker sink at volume 70 (the persisted
desired volume), the card's active profile was
`a2dp-sink`, and the hub's default sink was unchanged. A bounded HFP profile probe at 23:35Z
confirmed the silent capture source and that `gbt-audio` relinks the stream back to the speaker
 sink after returning to `a2dp-sink`; the capture gap still hides the link's earlier history.
Checked again 2026-12-20 17:16Z: `link-status` and `stream-status` were fresh, the stream was
`linked` and `flowing` at volume 40 (the persisted desired volume; the earlier 14:00Z reading saw
70, so it was changed since), and the card was on `headset-head-unit-msbc` because a capture
listener attached to `capture.fifo` is open (not owned by this checkout; `capture_flowing` is
true). Listeners come and go: one was attached at 17:36:44Z when this was last checked (17:58Z),
and the bridge logs each close with `capture listener disconnected; restoring playback profile`
and the `a2dp-sink` restore that follows. Playback during capture uses the mono HFP output sink;
the hub's default sink was unchanged.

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
  on the speaker sink, and publishes link, stream and capture state in `stream-status`.
- The connect loop (`goluboytooth`) keeps the configured speaker connected and rewrites
  `link-status` every pass. Its history since the capture stopped at 2026-12-17 07:16Z is mostly
  UNKNOWN; the journal shows the link gaps (see State above).

## Tests

`zig build test` runs everything (no radio or speaker needed) and prints nothing on success.
For the count and per-test lines, run `zig test src/root.zig`: it ends with `All N tests passed.`
To run one test, name it with a filter:

```sh
zig test src/root.zig --test-filter "refused connect"
zig test src/root.zig --test-filter btsnoop      # the 28 btsnoop tests, plus the root test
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
