# goluboytooth

*"Goluboy" is Russian for light blue.*

Bluetooth that nobody has to think about. The speaker and keyboard belong to the home, not to
whichever computer happened to pair with them last. One always-on box holds the pairings; other
computers reach the devices over the network. Every connection is disposable: anything may be
killed, reset or switched off, and the system comes back without a human.

**State:** the speaker is connected and playing. It was unreachable from 2026-12-24 14:51:48Z
(the connect loop logged `speaker: UNKNOWN (unreachable)` from 14:51:59Z) until
2026-12-25 14:14:19Z, a 23h22m gap; after a 9-second sink-loss blip
(14:14:40Z `audio: speaker sink lost; waiting for it to return`, 14:14:49Z relinked) the link
has been stable. The Bose is Mishe's voice in the house and Mishe's `speaker` role (tauftauf
plant) speaks and acknowledges through the gbt hub with `netaudio send` while
`~/.config/goluboytooth/link-status` says `connected`. While the speaker sink is absent the
audio service does not bind UDP 47990 (`ss -lunp | grep ':47990'` is empty), so `netaudio send`
times out with `netaudio: hub unreachable or route not ready (no reply within 5s)`; the unit
still reports active and `stream-status` stays fresh with `error:"no_speaker_sink"`. The capture
listener attaches in short sessions: `audio_listener.py` (a tauftauf plant process) opens and
closes `~/.config/goluboytooth/capture.fifo`, the bridge switches the card to
`headset-head-unit-cvsd` while one is attached, and restores `a2dp-sink` and relinks when it
closes. Since the 14:14Z reconnect the bridge journal shows 49 `capture profile
headset-head-unit-cvsd selected` lines and 45 `capture profile restored to a2dp-sink` lines
(14:14:20Z–20:37:11Z), each close relinking the stream at volume 40%. Sessions in the last hour
ran 19:36:56Z–19:41:31Z, 19:51:31Z–19:52:36Z, 20:02:36Z–20:03:49Z, 20:13:48Z–20:14:53Z,
20:24:54Z–20:26:06Z and 20:36:06Z–20:37:11Z. At 20:39Z no listener was attached
(`card_profile:"a2dp-sink"`, `capture_flowing:false`). For the current state read
`card_profile` and `capture_flowing` in `stream-status`. **Milestone 1** is the Bose as both
Mishe's mouth and ears: row 4.5 in
[Acceptance](docs/acceptance.md) is `verified`,
while the capture path is proven by no-radio tests; live HFP speech on this host was heard on
2026-12-21 through `headset-head-unit-cvsd` (capture RMS
42–675 quiet, listener RMS 50–1000, zero-crossing count 1100–2700, Russian speech transcribed),
while `headset-head-unit-msbc` delivered comfort noise (capture RMS 12–38, nonzero share 97–98%,
listener zero-crossing count ~6200, no speech). The bridge-owned FIFO capture target
`~/.config/goluboytooth/capture.fifo` (s16le mono 16 kHz) selects `headset-head-unit-cvsd` by
default on open (`GBT_CAPTURE_PROFILE` overrides) and restores `a2dp-sink` on close while
playback relinks; a mid-session capture source change or gap keeps the listener attached and
restarts recording on the new source. If the card's profile is reset to `a2dp-sink` from outside
the bridge mid-session (for example after an SCO link drop), the bridge notices the card left the
capture profile and re-selects it so capture resumes without the listener closing, including
when the card profile read is temporarily unreadable (at most three blind attempts per reset).
`stream-status` publishes
`capture_device`, `capture_target`, `capture_flowing` and `capture_error`, plus the capture
content level `capture_rms` and `capture_nonzero_share` (null when idle or stale, so a flowing
but digitally silent microphone reads RMS 0), and the card's active
`card_profile` and `a2dp_sink_available` (each null when the card or its profile list cannot be
read; a bridge installed before these fields existed shows neither until `install-hub.sh` and an
audio-unit restart run, see [Deploying](docs/deploy.md#hub-mesh-home)). The breaker attacked
it with early listener closes, `kill -9` of an attached listener and of the bridge mid-capture,
an unreadable card profile, and a recorder that ignores TERM; each defect found was fixed with a
no-radio test, and the final re-attack (every capture test, three consecutive restarts, a crash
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
connect loop's journal is the one exception. It printed `UNKNOWN (unreachable)` at 2026-12-18
21:11Z and `connected` again at 21:14Z (3 minutes), again `UNKNOWN (unreachable)` at 2026-12-19
09:33Z with `connected` 16 s later, and again `UNKNOWN (unreachable)` at 2026-12-19 21:36Z with
`connected` at 21:41Z (4 m 38 s; the loop was restarted at 21:37Z while the speaker was away, and
the audio service logged the speaker sink lost at 21:36:31Z and the stream linked to it again at
21:41:12Z). Since then it shows shorter gaps, each followed by `connected`: 2026-12-21 10:37Z
(9 s), 10:50Z (10 s), 10:50:51Z (10 s), 10:51:48Z (15 s), 10:53Z (the loop was restarted at
10:57:20Z), 10:58:50Z (10 s), 14:36:46Z (18 s), 2026-12-22 05:40:14Z (9 s), and the long one
from 2026-12-24 14:51:48Z to 2026-12-25 14:14:19Z (23h22m).

Live checks are a snapshot, not a durable fact. To do one:
`cat ~/.config/goluboytooth/link-status` (must say `connected` and have been rewritten within
the last 30 seconds), `cat ~/.config/goluboytooth/stream-status` (must be under 30 seconds old;
`linked` and `flowing` true cover playback, `capture_flowing`, `capture_rms` and
`capture_nonzero_share` cover capture), `systemctl --user is-active goluboytooth.service
goluboytooth-audio.service`, `ss -lunp | grep ':47990'` (the audio service listens on UDP 47990
only while it sees the speaker sink, so with the speaker connected the service must be listening
and an empty result means a stalled audio service even when the unit is active and the status
files are fresh; with no speaker sink the empty result is expected and matches
`error:"no_speaker_sink"`), `pactl get-default-sink`
`(unchanged) and `bluetoothctl info` (`Connected: yes`). At 2026-12-25 20:39Z the
speaker was connected: `link-status` rewritten 20:39:08Z `connected`; `stream-status` written
20:39:07Z with `link:"connected"`, `link_fresh:true`, `linked:true`, `flowing:true`,
`volume:40`, `error:null`, `speaker_sink`/`stream_sink` `2436520`, `a2dp_sink_available:true`,
`card_profile:"a2dp-sink"`, `capture_flowing:false`, `capture_error:null`,
`capture_rms:null`; both units active (connect loop `goluboytooth.service` MainPID 2407633
since 2026-12-24 16:27:33Z, audio `goluboytooth-audio.service` MainPID 3498396 since
2026-12-25 17:37:22Z, NRestarts=0); `ss -lunp | grep ':47990'` showed `netaudio` pid
3498441 listening on `0.0.0.0:47990`; default sink unchanged (the S/PDIF output);
`bluetoothctl info` showed the speaker paired, bonded and `Connected: yes`, battery 90%;
persisted volume 40. The previous check, at 2026-12-25 20:29Z, was the same idle state on
speaker sink 2432656 (`link-status` rewritten 20:29:27Z, `stream-status` written 20:29:32Z,
battery 100%). An earlier check, at 2026-12-25 19:31Z, was the same idle state on
speaker sink 2412108 (`link-status` rewritten 19:30:51Z, `stream-status` written 19:30:54Z).
An earlier check, at 2026-12-25 18:59Z, was the same idle state on
speaker sink 2400103 (`link-status` rewritten 18:59:06Z, `stream-status` written 18:59:07Z).
An earlier check, at 2026-12-25 17:28Z, was the same idle state on speaker sink 2368191
(`link-status` rewritten 17:28:09Z, `stream-status` written 17:28:13Z). An earlier check, at
2026-12-25 15:57Z, caught a capture listener attached: `stream-status` written 15:57:33Z with
`speaker_sink`/`stream_sink` `2338500`, `card_profile:"headset-head-unit-cvsd"`,
`capture_flowing:true`, `capture_rms:85`, `capture_nonzero_share:98`; the listener closed at
15:59:07Z and the stream relinked at volume 40%. An earlier check, at 2026-12-25 08:15Z, was
while the speaker was unreachable:
`link-status` `not-connected`; `stream-status` `error:"no_speaker_sink"`, `speaker_sink:null`,
`card_profile:null`; both units active; `ss -lunp | grep ':47990'` empty; `netaudio send`
exited 1 after 5 s with the unreachable line; `Connected: no`. Earlier unreachable checks
(06:25Z, 05:50Z, 03:35Z, 17:31Z) were the same and are in git history. The last healthy check
before the outage was 2026-12-24 14:30Z: `link-status` rewritten 14:30:18Z `connected`;
`stream-status` written 14:30:22Z with `linked:true`, `flowing:true`, `volume:40`, `error:null`,
`a2dp_sink_available:true` on speaker sink 2103414; capture flowing on
`headset-head-unit-cvsd` (RMS 904, nonzero 100%); both units active; default sink the S/PDIF
output; battery 100%. A capture listener was
attached (`cat` on `capture.fifo`); the bridge journal since 14:00Z had no error, with the
capture profile selected at 14:22:44Z and 14:27:30Z and each selection followed by the stream
relinking and volume 40% reapplied. The bridge logged `speaker sink lost; waiting for it to
return` at 14:51:49Z, just after the speaker dropped, and the loop logged
`speaker: UNKNOWN (unreachable)` from 14:51:59Z.
Volume follows the persisted desired volume (`~/.config/goluboytooth/volume`: 50 earlier, 40
since 2026-12-22 16:37Z). The card was `headset-head-unit-msbc` once on 2026-12-21 at 02:50Z,
with a `cat` listener attached to `capture.fifo` (not owned by this checkout); listeners come and go,
and the bridge logs each close with `capture listener disconnected; restoring playback
profile` and the `a2dp-sink` restore that follows.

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
  `link-status` every pass. One connect pass has a single deadline (the 10-second connect
  budget in [Design](docs/design.md)); when BlueZ reports the link up but there is no audio
  transport, the loop asks for the A2DP profile within the first half of that deadline. If
  that fails or does not answer in time, it disconnects and reconnects the link within the
  rest instead of retrying a stale `Connected` state forever, so a slow BlueZ reply cannot
  stretch a pass past the budget (see [Deploying](docs/deploy.md)). `goluboytooth --once
  DEVICES.json [STATUS_FILE]` prints the state and exits after one pass (exit 1 if `STATUS_FILE`
  cannot be written or `DEVICES.json` cannot be read or parsed; an unreadable site file leaves
  `STATUS_FILE` untouched; any argument starting with `-` other than `--once` is refused with
  usage and exit 3). Its history since the capture stopped at 2026-12-17 07:16Z is mostly
  UNKNOWN; the journal shows the link gaps (see State above).

## Tests

`zig build test` runs everything (no radio or speaker needed) and prints nothing on success.
For the count and per-test lines, run `zig test src/root.zig`: it ends with `All N tests passed.`
To run one test, name it with a filter:

```sh
zig test src/root.zig --test-filter "refused connect"
zig test src/root.zig --test-filter btsnoop      # 29 tests: the 28 btsnoop tests plus the root test
```

A filter that matches nothing is not an error: it prints `All 1 tests passed.` with only the
root test. Check that the line above names the test you meant. Each documented failure is
replayed by a test whose comment cites it; [Acceptance](docs/acceptance.md#which-test-replays-which-row)
names a test for each row.

`tools/install-hub.sh` installs the connect loop and the audio receiver on the hub; other
computers run `netaudio send HUB_IP 47990` on raw stereo s16le 48 kHz audio. A receiver that
cannot bind its port or address exits 1 with one line on stderr:
`netaudio: cannot bind the receive address (in use or unavailable)`. An invalid receive address
or port (on `send` or `receive`) prints the usage line and exits 3; `netaudio send` with an
invalid HOST exits 1 with `netaudio: invalid or unresolvable HOST`.

- [Design](docs/design.md): what we are building and why
- [Acceptance](docs/acceptance.md): what has to be true, row by row
- [Deploying](docs/deploy.md): hub install, clients and hardware checks

Public domain (CC0). Gate: `tools/gate.sh`.
