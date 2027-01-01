# goluboytooth

*"Goluboy" is Russian for light blue.*

Bluetooth that nobody has to think about. The speaker and keyboard belong to the home, not to
whichever computer happened to pair with them last. One always-on box holds the pairings; other
computers reach the devices over the network. Every connection is disposable: anything may be
killed, reset or switched off, and the system comes back without a human.

**State:** the speaker is connected as of 2027-01-01 08:06Z, after the hub rebooted at
2027-01-01 03:29:33Z (the previous boot ended 2027-01-01 00:38:16Z). The connect loop logged
`speaker: UNKNOWN (unreachable)` at 03:29:47Z, `connected` at 03:41:47Z, `UNKNOWN
(unreachable)` at 04:27:27Z and `connected` again at 04:27:33Z. The card is currently on
`headset-head-unit-cvsd` with `a2dp_sink_available:false` (no `a2dp-sink` profile listed), so
the stream plays over HFP; `gbt-audio` has logged `capture profile restore failed; retrying`
about once a second since 04:27:34Z (11967 lines by 08:06:45Z). Both user units are active
since 03:29:47Z with NRestarts=0 (connect loop MainPID 1697, audio MainPID 1701,
wireplumber MainPID 1705) and no capture listener is attached. In the previous boot (2026-12-31 07:58:17Z to 2027-01-01
00:38:16Z) the speaker was connected as of 2026-12-31 08:17Z, after the hub rebooted at
2026-12-31 07:58:13Z (the boot before that ended 2026-12-27 18:07:56Z). Both user units came
back active at 07:58:28Z, but the speaker stayed
unconnected for 19 minutes: after the headless boot logind reported the seat state
`lingering`, so WirePlumber 0.4 never started its BlueZ monitor and registered no A2DP
endpoints; BlueZ logged `a2dp-sink profile connect failed ... Protocol not available` every
5 s. Installing the WirePlumber drop-in `bluez_monitor.properties["with-logind"] = false`
(`tools/install-hub.sh` installs it; apply with `systemctl --user restart wireplumber.service`)
registered the endpoints at 08:17:31Z and the connect loop reported `connected` at 08:17:37Z;
`stream-status` at 08:17:47Z has `link:"connected"`, `linked:true`, `flowing:true`,
`volume:40`, `card_profile:"a2dp-sink"`, `a2dp_sink_available:true`, and the default sink is
unchanged (S/PDIF). That fix did not prevent A2DP loss on the next boot: with the drop-in
already installed, the 2027-01-01 03:29:33Z boot still logged `a2dp-sink profile connect
failed ... Protocol not available` at 03:29:47Z, 1 s before WirePlumber registered 19 endpoints
at 03:29:48Z, and the card has listed no `a2dp-sink` profile since, so the stream plays over HFP
(`headset-head-unit-cvsd`) and row 2.7 stays `owner`. Before that failure it was connected from 2026-12-25 14:14:49Z until
21:10:08Z, after a 23h22m gap (unreachable from 2026-12-24 14:51:48Z to 2026-12-25
14:14:19Z), and briefly reconnected on 2026-12-26 from 16:40:51Z until 16:41:13Z (22 s). The
08:11Z snapshot taken before the fix showed `Connected: no` in all 8 samples 5 s apart over
08:10:57Z–08:11:32Z with 0 `MediaTransport1` objects, 159 `Protocol not available` lines
for `a2dp-sink` and 159 for `a2dp-source`, and no bluez sink; the full pre-fix snapshot is in
git history.


The Bose is Mishe's voice in the house
and Mishe's `speaker` role (tauftauf plant) speaks and acknowledges through the gbt hub with
`netaudio send` while `~/.config/goluboytooth/link-status` says `connected`. While the speaker
sink is absent the hub either has no UDP receiver (if the bridge has had no speaker sink since it
started: `ss -lunp | grep ':47990'` is empty and `netaudio send` times out with `netaudio: hub
unreachable or route not ready (no reply within 5s)`), or the receiver is still bound from
before the drop and answers NOT-READY (`netaudio send` exits 1 at once with `netaudio: route
not ready (speaker link is not connected or its status is stale)`). At 2026-12-31 08:11Z the
first case held: `ss -lunp | grep ':47990'` was empty, and `netaudio send 127.0.0.1 47990`
printed `netaudio: hub unreachable or route not ready (no reply within 5s)` and exited 1. Both
units stay active and `stream-status` stays fresh with `error:"no_speaker_sink"`.
The capture listener attaches in short sessions: `audio_listener.py` (a tauftauf plant process) opens and closes
`~/.config/goluboytooth/capture.fifo`, the bridge switches the card to `headset-head-unit-cvsd`
while one is attached, and restores `a2dp-sink` and relinks when it closes. Since the 14:14Z
reconnect the bridge journal shows 54 `capture profile headset-head-unit-cvsd selected` lines
(14:22:01Z–21:09:57Z) and 49 `capture profile restored to a2dp-sink` lines
(14:14:20Z–20:59:57Z), each close relinking the stream at volume 40%; the 54th selection at
21:09:57Z was not restored because the link dropped during capture (21:10:08Z). Recent real
sessions ran 20:58:45Z–20:58:50Z and 20:58:52Z–20:59:57Z; the two pairs at 20:47:11Z–20:47:44Z
and 20:47:47Z–20:48:45Z came from an accidental manual `packaging/gbt-audio.sh` start during a
docs check. Earlier sessions are in git history. For the current state read `card_profile`,
`capture_flowing` and `link` in `stream-status`. **Milestone 1** is the Bose as both
Mishe's mouth and ears: row 4.5 in [Acceptance](docs/acceptance.md) is `verified` (the restore
bound is cleared at capture-session start and early-close reap), while the capture path is
proven by no-radio tests; live HFP speech on this host was heard on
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
`netaudio.exe` cross-builds, and the readiness wait bounds each attempt with a kernel-timed
receive on POSIX (the hub), or a concurrent receive canceled at the deadline on Windows, whose
Zig 0.17.1 I/O backend has no timed UDP receive; so the documented Windows send command can
stream. Playing from a real Windows PC remains an owner exercise (row 4.7).

When the speaker sink is lost or the sink-input vanishes, the bridge restarts the playback
pipeline: it stops both `netaudio receive` and `pw-play`, escalates to SIGKILL after one second
when either ignores SIGTERM (live `pw-play` was seen with SIGTERM blocked), and reaps both
before retrying, so a stuck player cannot wedge the bridge or leave the receiver bound to the
UDP port. Replay it with
`zig test src/root.zig --test-filter "a vanished sink-input with a player that ignores TERM is killed and restarted"`.

The 24-hour link baseline is recorded in [the report](docs/baseline-report.md). No recording has
been made since 2026-12-17 07:16Z, so the link's history after that is mostly UNKNOWN:
`bluetoothctl info "$(jq -r .speaker.address ~/.config/goluboytooth/devices.json)"` shows whether the speaker is
connected right now, but not how long it has been up. The
connect loop's journal is the one exception. It printed `UNKNOWN (unreachable)` at 2026-12-18
21:11Z and `connected` again at 21:14Z (3 minutes), again `UNKNOWN (unreachable)` at 2026-12-19
09:33Z with `connected` 16 s later, and again `UNKNOWN (unreachable)` at 2026-12-19 21:36Z with
`connected` at 21:41Z (4 m 38 s; the loop was restarted at 21:37Z while the speaker was away, and
the audio service logged the speaker sink lost at 21:36:31Z and the stream linked to it again at
21:41:12Z). Since then it shows shorter gaps, each followed by `connected`: 2026-12-21 10:37Z
(9 s), 10:50Z (10 s), 10:50:51Z (10 s), 10:51:48Z (15 s), 10:53Z (the loop was restarted at
10:57:20Z), 10:58:50Z (10 s), 14:36:46Z (18 s), 2026-12-22 05:40:14Z (9 s), the long one
from 2026-12-24 14:51:48Z to 2026-12-25 14:14:19Z (23h22m), and a brief reconnect on
2026-12-26: `connected` at 16:40:51Z and `UNKNOWN (unreachable)` again at 16:41:13Z (22 s;
the audio service logged `speaker sink found; volume 40%` at 16:40:52Z and `speaker sink
lost; waiting for it to return` at 16:41:03Z).

Live checks are a snapshot, not a durable fact. To do one:
`cat ~/.config/goluboytooth/link-status` (must say `connected` and have been rewritten within
the last 30 seconds), `cat ~/.config/goluboytooth/stream-status` (must be under 30 seconds old;
`linked` and `flowing` true cover playback, `capture_flowing`, `capture_rms` and
`capture_nonzero_share` cover capture), `systemctl --user is-active goluboytooth.service
goluboytooth-audio.service`, `ss -lunp | grep ':47990'` (with the speaker connected the audio
service must be listening on UDP 47990 and an empty result means a stalled audio service even
when the unit is active and the status files are fresh; with no speaker sink the port may be
empty because the bridge has not seen a sink since it started, or still bound because the receiver was
started before the sink was lost, in which case it answers NOT-READY), `pactl get-default-sink`
(unchanged) and `bluetoothctl info "$ADDR"` where `ADDR` is `.speaker.address` of
`~/.config/goluboytooth/devices.json` (`Connected: yes`). At 2027-01-01 08:06Z the speaker was
connected: `link-status` rewritten 08:06:36Z `connected`; `stream-status` written 08:06:38Z
with `link:"connected"`, `link_fresh:true`, `speaker_sink:"17585"`, `stream_sink:"17585"`,
`linked:true`, `flowing:true`, `volume:40`, `error:null`, `card_profile:"headset-head-unit-cvsd"`,
`a2dp_sink_available:false`, `capture_flowing:false`; both user units active since the
03:29:33Z boot with NRestarts=0 (connect loop `goluboytooth.service` MainPID 1697, audio
`goluboytooth-audio.service` MainPID 1701, both since 03:29:47Z) and `wireplumber.service`
active (MainPID 1705 since 03:29:47Z); `ss -lunp | grep ':47990'` shows `netaudio` (pid 158917)
listening on 0.0.0.0:47990; default sink unchanged (the S/PDIF output); `bluetoothctl info`
showed the speaker paired, bonded and `Connected: yes` in all 4 samples 5 s apart over
08:06:18Z–08:06:33Z; the `Bose Revolve SoundLink` bluez5 sink is at volume 0.40 with the
stream playing to it; persisted volume 40. The card's listed profiles are `off`,
`audio-gateway`, `headset-head-unit`, `headset-head-unit-cvsd` and `headset-head-unit-msbc`
(no `a2dp-sink`, so `a2dp_sink_available:false`), and the sink is 1-channel 8 kHz HFP.
The audio journal shows `capture profile restore failed; retrying` every second or so since
04:27:34Z (3099 lines by 05:27:17Z, 4003 by 05:45:18Z, 6133 by 06:24:42Z, 8676 by 07:09:09Z, 11967 by 08:06:45Z,
still ongoing), and `stream linked to the speaker sink` at 04:27:34Z.
Capture sessions in this boot still logged `capture listener disconnected; restoring playback
profile` every 11 minutes or so (04:38:35Z through 06:07:14Z) with no
profile switch, because the installed bridge predates the fixes. The installed bridge
(`~/.local/bin/gbt-audio`, Dec 31 16:50) is older than `packaging/gbt-audio.sh` (latest
d6395ec at 06:35:07Z: ad545d7's bounded restore plus clearing the bound at capture-session
start and early-close reap), whose restore is
bounded when `a2dp-sink` is unavailable or a lying `pactl` accepts it; the fixed script starts only
after `tools/install-hub.sh` and a `goluboytooth-audio.service` restart (see
[Deploying](docs/deploy.md#hub-mesh-home)). A capture listener was attached 05:34Z–05:45:05Z
(`capture_flowing:true`, `capture_rms:0`, `capture_nonzero_share:0`, then `capture listener
disconnected; restoring playback profile`), and `stream-status` at 05:45:52Z was back to
`capture_flowing:false` with `linked:true`, `flowing:true`. Earlier live check: at
2026-12-31 08:21Z the speaker was connected: `link-status` rewritten 08:21:27Z `connected`;
`stream-status` written 08:21:29Z with `link:"connected"`, `speaker_sink:"2869"`,
`stream_sink:"2869"`, `linked:true`, `flowing:true`, `volume:40`, `error:null`,
`card_profile:"a2dp-sink"`, `a2dp_sink_available:true`; both user units active since the
07:58:13Z boot with NRestarts=0 (MainPID 1768 and 1772) and `wireplumber.service` active
(MainPID 118382); `netaudio` listening on 0.0.0.0:47990; default sink unchanged (S/PDIF);
`bluetoothctl info` showed the speaker paired and bonded, `Connected: yes` in all 4 samples 5 s
apart over 08:21:29Z–08:21:49Z; persisted volume 40. The journal shows `speaker: connected` at
08:17:37Z and `audio: stream linked to the speaker sink` at 08:17:38Z and again at 08:18:42Z
after one `audio: playback stopped; retrying` at 08:18:39Z (three `stream node 65 error: no
target node available` lines as `wireplumber.service` was restarted at 08:18:39Z). Earlier live
check: at 2026-12-31 08:11Z, before the WirePlumber drop-in was installed, the speaker was
not connected: `link-status` rewritten 08:11:35Z `not-connected`, `stream-status` written
08:11:36Z with `link:"not-connected"`, `linked:false`, `flowing:false`, `volume:null`,
`error:"no_speaker_sink"`, `card_profile:null`, `a2dp_sink_available:null`, no listener on
UDP 47990, `Connected: no` in all 8 samples 5 s apart over 08:10:57Z–08:11:32Z with 0
`MediaTransport1` objects, `wpctl status` showing no bluez sink, and `netaudio send 127.0.0.1
47990` exiting 1 with `netaudio: hub unreachable or route not ready (no reply within 5s)`;
`bluetoothd` (pid 949, started 07:58:19Z) logged `a2dp-sink profile connect failed ...
Protocol not available` 159 times and the same for `a2dp-source` 159 times, every 5 s from
07:58:28Z to 08:11:35Z, with 0 `Device or resource busy` and 0 `Host is down` lines in this
boot. At 2026-12-27 06:39Z the speaker was also not connected, with `Connected: no` in all 8
samples, 5068 `Device or resource busy` lines from `bluetoothd` pid 1216811 since 20:38:04Z
and 492 SDP `Host is down` lines; snapshots before that are in git history.
The connect loop's history since the capture
stopped at 2026-12-17 07:16Z is mostly UNKNOWN; the journal shows the link gaps listed above.
Volume follows the persisted desired volume (`~/.config/goluboytooth/volume`: 50 earlier, 40
since 2026-12-22 16:37Z). The bridge logs each capture listener close with `capture listener
disconnected; restoring playback profile` and the `a2dp-sink` restore that follows; listeners
come and go, and one on 2026-12-21 02:50Z used `headset-head-unit-msbc`.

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
  It is the installed copy of `packaging/gbt-audio.sh`; `zig build` produces only `btsnoop`,
  `leakcheck`, `goluboytooth`, `netaudio` and `gbt`.
- `gbt rec NAME...` on the hub records named endpoints from the site file's `endpoints` object
  to `NAME.wav` (16 kHz mono s16le) until Ctrl-C/SIGTERM; the header is rewritten after every
  block so a `kill -9` leaves a playable file. A duplicated name is recorded once (the repeat is
  ignored, so the WAV is never reopened or clobbered, and a duplicate is never reported silent or
  unknown). It reads only `endpoints` (the connect loop reads the same file's `speaker` object)
  and keeps running even when every named endpoint failed; an unknown or absent endpoint is
  named on stderr as soon as the command starts, a silent one when the command ends, and the
  exit code is 1 while the good ones recorded. On the Mac,
  `packaging/install-mac.sh` builds `packaging/mac-recorder.c` with the
  Mac's own clang and installs `gbt` and `mac-recorder` in `~/.local/bin`; `GBT_BIN_DIR` and
  `GBT_CLANG` override the destination and compiler. `packaging/gbt rec mac` runs the recorder and
  pipes its raw stream over SSH (`GBT_HUB`, remote FIFO `GBT_MAC_FIFO`) into the hub's `mac`
  pipe endpoint; SSH, hub-reader, recorder or launcher death stops the mic and connection. Ctrl-C
  sends SIGTERM and then SIGKILL after a 1-second grace, so a recorder or `ssh` that ignores
  SIGTERM cannot keep the launcher waiting. `gbt rec bose mac` on the Mac records both mics:
  the hub writes `bose.wav` and `mac.wav` together, waits for Bose samples to flow (bounded)
  before starting the Mac recorder, and on Ctrl-C the launcher copies both files into the Mac's
  current folder; the two recordings start within 0.5 s of each other. An unknown endpoint name
  is named on stderr (`gbt rec: NAME: unknown endpoint`) and makes the exit code 1; any name
  other than `bose` or `mac` is left out and not sent to the hub, so `gbt rec bose bogus`
  records only `bose.wav`.
- The connect loop (`goluboytooth`) keeps the configured speaker connected and rewrites
  `link-status` every pass. A pass that finds BlueZ reporting the link up with no audio
  transport asks for the A2DP profile within the first half of the 10-second connect
  budget in [Design](docs/design.md). If that fails or does not answer in time, it
  disconnects the link and rebuilds it on the next pass instead of retrying a stale
  `Connected` state forever or racing BlueZ services that are still disconnecting; the
  observation and that teardown share the same 10-second budget from the observation's
  start, so a slow BlueZ reply cannot stretch a pass past the budget (see
  [Deploying](docs/deploy.md)). A link-down `Connect` gets its own full 10-second deadline
  from the call's start, so a slow observation does not cut a valid slow attempt. If BlueZ
  refuses `Connect` because another attempt is stuck (`org.bluez.Error.InProgress` or
  `org.bluez.Error.Busy`) while the link stays `Connected: no`, the loop clears it with
  `Disconnect` and retries `Connect` in the same pass within the connect deadline. A retry
  still unanswered after reaching the radio leaves the pass to poll its post-connect
  observation for the rest of its observe + connect + observe budget, spacing its looks so
  the last finishes inside that budget even when a look is slow; a link that lands just
  after the deadline is reported connected instead of costing another pause; a poll that
  ends without a link reports the observed link-down, never UNKNOWN. If `Disconnect`
  already used the whole deadline, the retry never reached the radio and the pass reports
  unreachable at once.
  `goluboytooth --once
  DEVICES.json [STATUS_FILE]` prints the state and exits after one pass (exit 1 if `STATUS_FILE`
  cannot be written or `DEVICES.json` cannot be read or parsed; an unreadable site file leaves
  `STATUS_FILE` untouched; any argument starting with `-` other than `--once` is refused with
  usage and exit 3). Its history since the capture stopped at 2026-12-17 07:16Z is mostly
  UNKNOWN; the journal shows the link gaps (see State above).

## Tests

`zig build test` runs everything (no radio or speaker needed) and prints nothing on success.
For the count and per-test lines, run `zig test src/root.zig`: it ends with `All N tests passed.`
It can take several minutes with little output (about 4m36s wall, 19 s CPU on the hub,
2026-12-31); that is not a hang. To run one test, name it with a filter:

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
`netaudio: cannot bind the receive address (in use or unavailable)`. An invalid PORT (on `send`
or `receive`; a port is 1 to 65535, so 0 is refused too) or receive ADDR prints the usage
line and exits 3; `netaudio send` with an invalid HOST exits 1 with
`netaudio: invalid or unresolvable HOST`, and `netaudio volume` with a value that is not an
integer from 0 to 100 (no leading zeros) exits 2 with `netaudio: volume must be an integer from
0 to 100`. `netaudio meter LEVEL_FILE` copies stdin to stdout unchanged and writes the latest
capture level to `LEVEL_FILE`; an unwritable `LEVEL_FILE` is silently ignored (exit 0), and a
missing or extra argument prints the usage line and exits 3. `netaudio fanout PRIMARY DIR
ATTACHED` is the bridge's capture fan-out, not a command to run by hand: it copies stdin to the
primary listener FIFO and every subscriber FIFO in `DIR` that has a reader, and creates
`ATTACHED` while a primary listener is paired (`docs/deploy.md#hub-mesh-home`).

- [Design](docs/design.md): what we are building and why
- [Acceptance](docs/acceptance.md): what has to be true, row by row
- [Deploying](docs/deploy.md): hub install, clients and hardware checks

Public domain (CC0). Gate: `tools/gate.sh`.
