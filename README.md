# goluboytooth

*"Goluboy" is Russian for light blue.*

Bluetooth that nobody has to think about. The speaker and keyboard belong to the home, not to
whichever computer happened to pair with them last. One always-on box holds the pairings; other
computers reach the devices over the network. Every connection is disposable: anything may be
killed, reset or switched off, and the system comes back without a human.

**State:** the Bose is connected and is Mishe's voice in the house; the ears are still the fallback
microphone. Mishe's `speaker` role (tauftauf plant) speaks and acknowledges through the gbt hub
with `netaudio send` while `~/.config/goluboytooth/link-status` says `connected` (rows 4.1–4.4
verified; the Note3 is only its fallback). **Milestone 1** is the Bose as both Mishe's mouth and
ears: row 4.5 is marked `landed` in [Acceptance](docs/acceptance.md), but the breaker returned it to
`todo` after repeated attacks and has not confirmed the latest fix, so it is not accepted. The
bridge-owned FIFO capture target
`~/.config/goluboytooth/capture.fifo` (s16le mono 16 kHz) selects `headset-head-unit-msbc` on
open and restores `a2dp-sink` on close while playback relinks, and `stream-status` publishes
`capture_device`, `capture_target`, `capture_flowing` and `capture_error`. The attacks found a
listener closing before recording started reported flowing with no listener, a `kill -9`
left the restarted bridge on the capture profile, and an attached-listener `kill -9` left an
orphan `pw-record` because the pidfile held the bridge PID. The bridge now handshakes the
write end, records the capture waiter's own PID, reaps the orphan and its `pw-record` at
startup, skips an unreadable card profile on the monitor ticks, and restores the observed
profile, with a test for each. The third attack reported that a `kill -9` with the listener still
attached can leave the old capture subshell and `pw-record` alive, so the restarted bridge can
start a second `pw-record` on the same FIFO; that is fixed and has a test. A fourth attack found
that skipping an unreadable profile left a `kill -9` restart on the capture profile; the bridge
now tries one bounded `a2dp-sink` restore per bridge start or capture end when the profile cannot
be read, with tests for idle start and `kill -9` restart. A fifth attack found that a listener
closing mid-capture with an unreadable profile took the waiter-exit path and skipped the capture-end
restore; the capture-end paths now reset that bound, with a test. The breaker has not confirmed the
latest fix, so the row is not verified.
On this host the HFP
source's live speech is still unverified: the 23:35Z probe heard a ~0.5 s transient then digital
silence (both codecs, with and without playback), and the switch drops A2DP until the audio
service relinks. **Milestone 2** is any Wi-Fi computer playing to the speaker without Bluetooth
setup: row 4.1 already carries the UDP path and row 4.6 (`todo`) owns the Windows `netaudio.exe`
sender.

The 24-hour link baseline is recorded in [the report](docs/baseline-report.md). No recording has
been made since 2026-12-17 07:16Z, so the link's history after that is mostly UNKNOWN:
`bluetoothctl info` shows whether it is connected right now, but not how long it has been up. The
connect loop's journal is the one exception: it printed `UNKNOWN (unreachable)` at 2026-12-18
21:11Z and `connected` again at 21:14Z (3 minutes), again `UNKNOWN (unreachable)` at 2026-12-19
09:33Z with `connected` 16 s later, and again `UNKNOWN (unreachable)` at 2026-12-19 21:36Z with
`connected` at 21:41Z (4 m 38 s; the loop was restarted at 21:37Z while the speaker was away, and
the audio service logged the speaker sink lost at 21:36:31Z and the stream linked to it again at
21:41:12Z). The loop restored after each of the three gaps. Checked 2026-12-19 23:43Z:
`~/.config/goluboytooth/link-status` said `connected` and was fresh, `stream-status` reported
`linked` and `flowing` on the speaker sink at volume 40, the card's active profile was
`a2dp-sink`, and the hub's default sink was unchanged. A bounded HFP profile probe at 23:35Z
confirmed the silent capture source and that `gbt-audio` relinks the stream back to the speaker
sink after returning to `a2dp-sink`; the capture gap still hides the link's earlier history.

Working today, without the speaker:

- `zig build btsnoop -- FILE...` lists every connect and disconnect in a recording with its time
  and reason code. `FILE` is required: with none it prints usage and fails.
- `zig build drops -- FILE...` reports each link: how long it lived, why it ended, the gap before
  the next, and a tally of distinct reasons. Over several files it pairs links across file
  boundaries. `FILE` is required: with none it prints usage and fails.
  No recording is committed (a capture can hold a bonding key; the leak check refuses one).
  To get one, record with `btmon -w FILE.snoop` while the speaker connects, or take a file
  from `.mishe-tauftauf/private/captures/` on the hub, then pass it as `FILE`.
- `tools/leakcheck.sh --staged|--tracked` refuses a device address, a radio capture or a bonding
  key before they reach git (the pre-commit hook and CI run it). A bonding key is 16 bytes of hex
  (32 digits), an optional separator between bytes, right after a `LinkKey`, `Link key`,
  `LongTermKey` or `Key=` label (`Key =` with whitespace before `=` also counts). It does not flag
  an unlabeled 32-digit hex string, so keep those out by hand. It accepts ordinary code and the
  exact placeholder addresses `00:00:00:00:00:00`, `AA:BB:CC:DD:EE:FF` and `11:22:33:44:55:66`: an
  example copied from documentation will not be flagged, so do not rely on it to prove the check
  works (an address with anything else around it, such as a real prefix, still counts).
- A second computer can play to the speaker over the network without knowing it is Bluetooth. The
  hub's audio service holds 5 seconds of audio in a ring buffer, so a link gap shorter than that
  loses no audio. It also plays only to the speaker: each stream is checked against the speaker
  sink once per second and moved back if it landed elsewhere, and a stream that cannot be moved is
  restarted. The desired volume is persisted in `~/.config/goluboytooth/volume` (default 60%);
  `netaudio volume` reads it and `netaudio volume 35` sets it without a restart. Before reading
  audio, `netaudio send` asks the hub whether the route is ready (at most 5 seconds) and exits 1
  with one documented stderr line when the host, hub, route or input is bad; the five lines are
  listed in [Deploying](docs/deploy.md). The datagram format is in `src/netaudio.zig`. The sender
  also cross-compiles for Windows (`zig build -Dtarget=x86_64-windows`), and
  [Deploying](docs/deploy.md#windows-computer) has the copy-and-send command; no Bluetooth setup
  is needed on that machine.
- The bridge owns the speaker capture path: reading `~/.config/goluboytooth/capture.fifo`
  streams raw s16le mono 16 kHz from the speaker's `bluez_input` source, switching the card to
  `headset-head-unit-msbc` while a listener is attached and restoring `a2dp-sink` when it closes;
  playback keeps moving back to the speaker sink. `stream-status` carries `capture_device`,
  `capture_target`, `capture_flowing` and `capture_error` (see [Deploying](docs/deploy.md)).
- The connect loop (`goluboytooth`) keeps the speaker named in
  `{"speaker": {"address": "..."}}` connected; `"wanted": false` leaves it alone. It ran against
  a fake BlueZ in tests and, since 2026-12-17 04:33Z, against the real speaker on the hub. Its
  status is only the last pass, but at 2026-12-19 19:07Z the loop process was alive and the
  status file was freshly rewritten, so the link was up then. Its history since the capture
  stopped at 07:16Z is mostly UNKNOWN, except the two drops the journal shows (see State above and
  [Deploying](docs/deploy.md)).

## Tests

`zig build test` runs everything (no radio or speaker needed) and prints nothing on success.
For the count and per-test lines, run `zig test src/root.zig`: it ends with `All N tests passed.`
To run one test, name it with a filter:

```sh
zig test src/root.zig --test-filter "refused connect"
zig test src/root.zig --test-filter btsnoop      # the 29 btsnoop tests, plus the root test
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
