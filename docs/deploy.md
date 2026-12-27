# Deploying the house audio

The hub is the one machine holding the Bluetooth bond. Other computers send raw audio over UDP and
never see Bluetooth. Nothing here changes the hub's default audio output.

## Working today, without the speaker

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
  listed below. The datagram format is in `src/netaudio.zig`. The sender also cross-compiles for
  Windows (see [Windows computer](#windows-computer)); no Bluetooth setup is needed on that
  machine.
- The bridge owns the speaker capture path: reading `~/.config/goluboytooth/capture.fifo`
  streams raw s16le mono 16 kHz from the speaker's `bluez_input` source, switching the card to
  `headset-head-unit-cvsd` while a listener is attached (`GBT_CAPTURE_PROFILE` overrides) and
  restoring `a2dp-sink` when it closes; playback keeps moving back to the speaker sink.
  `headset-head-unit-msbc` is not the default: on this Bose it delivered comfort noise instead
  of room speech (capture RMS 12–38, nonzero share 97–98%, zero-crossing count ~6200), while
  CVSD carried usable speech (RMS 42–675 quiet, zero-crossing count 1100–2700). `stream-status`
  carries `capture_device`, `capture_target`, `capture_flowing`, `capture_error`, `capture_rms`
  and `capture_nonzero_share` (see the Hub section below).
- The connect loop (`goluboytooth`) keeps the speaker named in
  `{"speaker": {"address": "..."}}` connected; `"wanted": false` leaves it alone. When BlueZ
  reports the link up but there is no audio transport, the loop first asks for the A2DP profile;
  if that fails or does not answer within half the connect budget, it disconnects the link and
  rebuilds it on the next pass instead of retrying a stale `Connected` state forever or hitting
  BlueZ services that are still disconnecting. A connect that tears a stale link down is
  counted against the same 10-second budget from the pass's observation, so observing and
  tearing down finish within 10 s and a slow reply cannot push a pass past the budget. A
  link-down `Connect` gets its own full 10-second deadline from the connect call's start, so a
  slow observation does not cut a slow valid attempt. If BlueZ
  refuses `Connect` because another attempt is stuck (`org.bluez.Error.InProgress` or
  `org.bluez.Error.Busy`) while the link stays `Connected: no`, the loop sends `Disconnect` on
  the connect deadline and retries `Connect` in the same pass; the refused call, `Disconnect`
  and retry share one 10 s connect budget. A retry that reached the radio and is still
  unanswered at that deadline may be landing, so the pass does not fail into another pause:
  its post-connect observation polls for the rest of the pass's observe + connect + observe
  budget, spacing its looks so the last finishes inside that budget even when a look is
  slow, and reports the late link as connected, or the last observed link-down (never
  UNKNOWN) when the budget ends. If `Disconnect` consumed the whole deadline, no retry
  reached the radio and the pass reports unreachable at once.
  A timed-out `Connect` is not cancelled in advance on
  the next pass: the link-down `Connect` is sent directly, so a stale `Disconnect` cannot hang
  and consume its budget; if the earlier attempt is still stuck, BlueZ refuses the `Connect` and
  the same reset path clears it. `connect` reuses the pass's observation instead of reading the
  object tree twice. It ran
  against a fake BlueZ in tests and, since 2026-12-17 04:33Z, against the real
  speaker on the hub. Its status is only the last pass, so a check also needs the file's age and
  the process: see the check recipe in the README's State paragraph. Last check 2026-12-27
  06:25Z: the speaker was NOT connected (dropped at 2026-12-26 21:10:08Z): `link-status`
  rewritten 06:25:28Z `not-connected`; `stream-status` written 06:25:28Z with
  `link:"not-connected"`, `speaker_sink:null`, `stream_sink:null`, `linked:false`, `flowing:false`,
  `volume:null`, `error:"no_speaker_sink"`, `card_profile:null`, `a2dp_sink_available:null`,
  `capture_flowing:false`; both units active (connect loop MainPID 2407633 since 2026-12-24
  16:27:33Z, NRestarts=0; audio MainPID 1284379 since 2026-12-26 18:33:24Z, NRestarts=1); no
  listener on UDP 47990 (`ss -lunp | grep ':47990'` empty); default sink unchanged; speaker
  paired and bonded with `Connected: no` in all 8 samples 5 s apart over 06:24:16Z–06:24:52Z,
  0 `MediaTransport1` objects; `wpctl status` showed no bluez sink; persisted volume 40;
  `netaudio send 127.0.0.1 47990` exited 1 in 5.00 s with `netaudio: hub unreachable or
  route not ready (no reply within 5s)`.
  `bluetoothd` (pid 1216811, restarted 2026-12-26 18:30:04Z) logged `profile connect failed
  ... Device or resource busy` in four bursts: 890 times from 2026-12-26 20:38:04Z to 21:17:51Z
  (636 `a2dp-sink`, 254 `a2dp-source`), none from 21:18Z to 23:24:27Z, 2076 `a2dp-sink`
  and 830 `a2dp-source` from 23:24:28Z to 01:53:17Z, none from 01:53:18Z to 04:11:29Z,
  1006 more (717 `a2dp-sink`, 289 `a2dp-source`) from 04:11:30Z to 04:55:35Z, none from
  04:55:36Z to 06:09:56Z, and 266 more (189 `a2dp-sink`, 77 `a2dp-source`) from 06:09:57Z to
  06:21:52Z (4966 in total since 20:42:18Z: 3544 `a2dp-sink`, 1422 `a2dp-source`);
  throughout it logs `Unable to get Hands-Free Voice gateway SDP record: Host is down` every
  ~50 s (472 total since 20:42:18Z, latest 06:25:17Z).
  Earlier checks (older snapshots; kept for the busy-error history): at 05:52Z not connected
  (`link-status` rewritten 05:51:57Z `not-connected`; `stream-status` written 05:50:43Z, same
  fields; `Connected: no` in all 8 samples 5 s apart over 05:50:53Z–05:51:28Z, 0
  `MediaTransport1` objects; `bluetoothd` logged 4700 busy failures in total since 20:42:18Z,
  latest 04:55:35Z, and 445 SDP `Host is down` lines since 20:42:18Z, latest 05:51:37Z;
  `netaudio send 127.0.0.1 47990` exited 1 in 5.07 s); at 04:59Z not connected
  (`link-status` rewritten 04:59:25Z `not-connected`; `stream-status` written 04:59:27Z, same
  fields; `Connected: no` in all 8 samples 5 s apart over 04:58:23Z–04:58:58Z, 0
  `MediaTransport1` objects; `bluetoothd` logged 4700 busy failures in total since 20:42:18Z,
  latest 04:55:35Z, and 381 SDP `Host is down` lines since 20:42:18Z, latest 04:59:06Z;
  `netaudio send 127.0.0.1 47990` exited 1 in 5.03 s); at 03:22Z not connected
  (`link-status` rewritten 03:22:00Z `not-connected`; `stream-status` written 03:22:00Z, same
  fields; `Connected: no` in all 8 samples 5 s apart over 03:18:52Z–03:19:27Z, 0
  `MediaTransport1` objects; `bluetoothd` logged no busy failures since 01:53:17Z and 313 SDP
  `Host is down` lines since 20:42:18Z, latest 03:21:27Z; `netaudio send 127.0.0.1 47990`
  exited 1 in 5.04 s); at 02:04Z not connected
  (`link-status` rewritten 02:04:32Z `not-connected`; `stream-status` written 02:04:34Z, same
  fields; `Connected: no` in all 8 samples 5 s apart over 02:03:55Z–02:04:30Z, 0
  `MediaTransport1` objects; `bluetoothd` logged no busy failures since 01:53:17Z and 220 SDP
  `Host is down` lines since 20:42:18Z, latest 02:04:27Z; `netaudio send 127.0.0.1 47990`
  exited 1 in 5.044 s); at 01:24Z not connected
  (`link-status` rewritten 01:23:56Z `not-connected`; `stream-status` written 01:24:03Z, same
  fields; `Connected` flapping between `yes` and `no` in 8 samples 5 s apart over
  01:22:47Z–01:23:23Z (six `yes`, two `no`), 0 `MediaTransport1` objects; `bluetoothd` logged
  890 busy failures from 20:38:04Z to 21:17:51Z (636 `a2dp-sink`, 254 `a2dp-source`), none
  from 21:18Z to 23:24:27Z, then 928 `a2dp-sink` and 371 `a2dp-source` from 23:24:28Z to
  00:41:03Z, and 702 `a2dp-sink` and 280 `a2dp-source` from 00:41:04Z to 01:24:15Z (latest
  01:24:14Z); `netaudio send 127.0.0.1 47990` exited 1 in 5.017 s); at 21:57Z not connected (`link-status` rewritten 21:57:52Z `not-connected`,
  `stream-status` written 21:57:57Z, same fields; `Connected: no` in all 8 samples 5 s apart
  over 21:57:57Z–21:58:32Z, 0 `MediaTransport1` objects; `bluetoothd` logged `profile
  connect failed ... Device or resource busy` 890 times from 20:38:04Z to 21:17:51Z (636
  `a2dp-sink`, 254 `a2dp-source`) and none
  since 21:18Z); at 20:38Z not connected (`link-status` rewritten 20:38:22Z `not-connected`,
  `stream-status` written 20:38:24Z, same fields; `Connected` flapping between `yes` and `no` in
  8 samples 5 s apart over 20:37:44Z–20:38:20Z (`no`, four `yes`, `no`, `yes`, `no`), 0
  `MediaTransport1` objects; `bluetoothd` logged `profile connect failed ... Device or
  resource busy` 852 times since 20:00Z (606 `a2dp-sink`, 246 `a2dp-source`), latest 20:37:46Z); at 19:33Z not connected, `Connected` flapping in 8 samples over 19:32:27Z–19:33:02Z
  (`no`, five `yes`, `no`, `yes`, `no`), `link-status` rewritten 19:33:41Z `not-connected`,
  `stream-status` written 19:33:15Z; at 18:56Z not connected, `Connected: no` in all 8 samples 5 s apart over
  18:55:28Z–18:56:04Z, no bluetoothd A2DP attempt after 18:50:31Z, no listener on UDP 47990,
  `netaudio send` exited 1 in 5.083 s; at 18:22Z not connected (`link-status` rewritten 18:21:54Z, `stream-status` written
  18:22:00Z, receiver bound pid 4094927 on UDP 47990, `Connected: yes`/`no` alternating,
  `netaudio send` exited 1 in 0.010 s with `netaudio: route not ready (speaker link is not
  connected or its status is stale)`); at 18:17Z
  the same not-connected state (`link-status` rewritten 18:17:47Z, `stream-status` written
  18:17:48Z, receiver bound, `Connected: no`); at 15:59Z
  no listener was on UDP 47990 and `netaudio send 127.0.0.1 47990` exited 1 after 5 s with
  `netaudio: hub unreachable or route not ready (no reply within 5s)`; at 15:21Z, 15:04Z, 14:52Z
  and 13:31Z the not-connected state was the same; at 13:19Z the receiver was still bound
  (`netaudio` pid 3498441 on `0.0.0.0:47990`) and `netaudio send 127.0.0.1 47990` exited 1 in
  0.046 s with `netaudio: route not ready (speaker link is not connected or its status is
  stale)`;
  at 20:49Z (2026-12-25) the speaker was connected (`link-status` rewritten 20:49:28Z
  `connected`, `stream-status` written 20:49:29Z, linked and flowing at volume 40 on speaker
  sink 2441010, `card_profile:"a2dp-sink"`, `capture_flowing:false`, `netaudio` listening on
  UDP 47990, both units active, default sink unchanged, battery 90%); at 20:39Z the same idle
  state on speaker sink 2436520 (battery 90%); at 15:57Z a capture listener was attached
  (`card_profile:"headset-head-unit-cvsd"`, capture flowing, RMS 85, nonzero 98%, speaker sink
  2338500).
  Since the 14:14Z reconnect the bridge journal shows 54 `capture profile
  headset-head-unit-cvsd selected` lines (14:22:01Z–21:09:57Z) and 49 `capture profile
  restored to a2dp-sink` lines (14:14:20Z–20:59:57Z), each close relinking the stream at volume
  40%. The 54th selection at 21:09:57Z was not restored because the link dropped during capture
  at 21:10:08Z. Recent real sessions ran 20:58:45Z–20:58:50Z and 20:58:52Z–20:59:57Z. The two
  pairs at 20:47:11Z–20:47:44Z and 20:47:47Z–20:48:45Z came from an accidental manual
  `packaging/gbt-audio.sh` start during a docs check, not a real capture listener; it was
  killed and the service units were unaffected. Earlier sessions are in git history.
  The link had been unreachable from 2026-12-24 14:51:48Z to 2026-12-25 14:14:19Z (23h22m),
  then connected from 14:14:49Z to 21:10:08Z, and briefly reconnected on 2026-12-26 from
  16:40:51Z (`speaker: connected`, stream linked at volume 40%) until 16:41:13Z (`UNKNOWN
  (unreachable)`; speaker sink lost at 16:41:03Z), 22 s. Its history since the capture stopped
  at 2026-12-17 07:16Z is mostly UNKNOWN, except the link gaps the journal shows (see the
  README's State paragraph and [the baseline report](baseline-report.md)).
- Ask the connect loop for the speaker state once and get an exit: `goluboytooth --once
  DEVICES.json [STATUS_FILE]` runs one pass (observe, and connect if wanted and not connected),
  prints `speaker: <state>` to stdout, writes `STATUS_FILE` when given, and exits 0. If
  `STATUS_FILE` cannot be written it still prints the state and exits 1. If `DEVICES.json` cannot
  be read or parsed it exits 1 without printing a state or writing `STATUS_FILE`. Without `--once`
  it loops as the service does and reports UNKNOWN. With no arguments, extra arguments, or any
  argument starting with `-` other than a leading `--once`, it prints usage and exits 3.

## Hub (mesh-home)

From the repository checkout, install the binaries, desired state and user units:

```sh
GBT_DEVICES="$PWD/.mishe-tauftauf/operator/devices.json" tools/install-hub.sh --enable
```

This copies the site's devices file to `~/.config/goluboytooth/devices.json` (mode 600), installs
`goluboytooth`, `netaudio` and `gbt-audio` in `~/.local/bin`, and enables two user units. It does
not start them. `AutoEnable=true` is already set in `/etc/bluetooth/main.conf`.

`gbt-audio --help` prints
`usage: gbt-audio (takes no arguments; runs the hub audio bridge)` and exits 3 before touching
PipeWire, the capture FIFO or the status files, so a probe cannot start a second bridge beside
`goluboytooth-audio.service`; for a one-shot status read use
`goluboytooth --once DEVICES.json [STATUS_FILE]` above. Running `gbt-audio` with no arguments
does start a bridge: it opens the capture FIFO, writes the status files under the same paths and
restores the same card profile as the service, so it competes with the running bridge (observed
2026-12-25: a 3-second probe replaced the service's idle capture waiter and deleted its pidfile,
printing its own restore failure); use the service or the tests, not a bare manual start.

`gbt-audio` runs as it was installed: after updating the repository, re-run `install-hub.sh` and
restart the audio unit (`systemctl --user restart goluboytooth-audio.service`) so a fixed bridge
script is the one running. Observed 2026-12-20: the unit had run since 15:15Z, before the 15:56Z
`packaging/gbt-audio.sh` fix, so during capture it logged `audio: volume changed; volume UNKNOWN`
every second (the installed copy still read only `front-left`, and the HFP sink reports `mono`);
the restart picked up the fix
(`audio: speaker sink found; volume 40%`, `stream-status` `"volume":40`).

The 24-hour baseline ended at 2026-12-17T04:27Z (see [the report](baseline-report.md)). Start the
units with:

```sh
systemctl --user start goluboytooth.service goluboytooth-audio.service
systemctl --user status goluboytooth.service goluboytooth-audio.service
journalctl --user -u goluboytooth -f
```

The first service keeps the speaker connected and rewrites `~/.config/goluboytooth/link-status`
with `connected` or `not-connected` on every pass. The audio service starts the UDP receiver
(`netaudio receive 0.0.0.0 47990`) only while it finds the BlueZ speaker sink matching the
configured speaker's address. If the bridge starts while the sink is absent it publishes
`error:"no_speaker_sink"` and sleeps 2 seconds, so nothing answers on UDP 47990 and `netaudio
send` fails after its 5-second probe with `netaudio: hub unreachable or route not ready (no
reply within 5s)` even though `goluboytooth-audio.service` is active. If the sink disappears
while the receiver is already running (observed 2026-12-25 21:10Z–2026-12-26 00:37Z), the receiver stays
bound and answers NOT-READY, so `netaudio send` fails at once (observed 0.001–0.03 s) with `netaudio: route
not ready (speaker link is not connected or its status is stale)`; `stream-status` still shows
`error:"no_speaker_sink"`, `linked:false`, `flowing:false`. Once the sink exists it plays only
to that sink; while the status is not `connected` (or is older than 30 seconds, so a dead
connect loop fails closed), received audio waits in the 5-second ring buffer. Both units have
`Restart=always`, so killing either process is harmless.
The desired volume lives in `~/.config/goluboytooth/volume` (one integer 0..100; default 60
when missing or malformed). `netaudio volume` prints the current setting and
`netaudio volume 35` atomically replaces it without restarting the bridge; the next stream start
or reconnect applies it, and a change while linked is applied on the next verify pass. After
setting, the bridge reads the sink back and logs the observed level (`audio: speaker sink
found; volume 60%`, or `audio: volume changed; volume 35%` when it changes); a failed set or a
readback that does not match the desired level is retried on the next verify pass, and a
reconnect reapplies the desired volume to the returning sink. The readback accepts either the
stereo `front-left` channel or the single `mono` channel (the HFP output sink used during
capture reports `mono`), so capture does not turn the volume into UNKNOWN. It never resets the
sink to 100%.
Because `pw-play` silently falls back to the default sink when `--target` does not resolve at
startup, the bridge checks each new sink-input,
moves it to the speaker sink if it landed elsewhere, and restarts the pipeline if it cannot;
its journal shows `audio: stream linked to the speaker sink` when the stream is on the speaker.
It keeps checking once per second while the stream plays (`GBT_VERIFY_INTERVAL` overrides this;
a malformed, non-positive or below-0.1-second value falls back to one second):
if the speaker sink disappears (profile switch, reconnect) it logs
`audio: speaker sink lost; waiting for it to return`, then moves the stream back when the sink
returns, or restarts the pipeline if the move fails or the sink-input vanishes. Restarting the
pipeline stops both `netaudio receive` and `pw-play`, escalates to SIGKILL after one second
when either ignores SIGTERM (live `pw-play` was observed with SIGTERM blocked and pending), and
reaps both before the next attempt, so a stuck player can neither wedge the bridge nor leave
the receiver bound to the UDP port. Reproduce it with
`zig test src/root.zig --test-filter "a vanished sink-input with a player that ignores TERM is killed and restarted"`.
The bridge also publishes `~/.config/goluboytooth/stream-status` (`GBT_STREAM_STATUS` overrides
the path) as one JSON object, atomically replaced by writing a sibling temp file and renaming it
into place on every verify pass and whenever an attempt fails or the speaker sink is missing.
Fields: `written` (unix seconds; a missing/unreadable file or one older than 30 seconds is
UNKNOWN), `link` and `link_fresh` (the word from `link-status`: `connected`, `not-connected` or
`unknown`, and whether that file was modified within 30 seconds), `speaker_sink` (speaker sink
id or null), `stream_sink` (the sink id actually carrying the stream, or null), `linked` (true
only when a numeric stream exists on the numeric speaker sink; non-numeric sink or sink-input ids are treated as absent), `flowing` (true only when `linked` and the link
is fresh `connected`; false means the stream is not draining), `volume` (observed sink
percentage 0..100, out-of-range or non-numeric readbacks are null), and `error` (the last route/send error code: `no_speaker_sink`,
`move_failed`, `move_back_failed`, `stream_missing`, `stream_vanished`, `pipeline_stopped` or
`pipeline_error`, cleared to null once the stream is linked and healthy; it never reports
`linked` or `flowing` while the stream is on another sink), `card_profile` (the bonded card's
active profile, or null when unreadable or its card block has no `Active Profile:` line), and
`a2dp_sink_available` (true/false whether the card
offers an available `a2dp-sink` profile, or null when the card or its profile list is unreadable or truncated before `Active Profile:`).
The old `link-status` file stays
unchanged for compatibility and is still passed to `netaudio receive`.
The bridge also owns the Bose capture path (row 4.5). Its stable listener target is the named pipe
`~/.config/goluboytooth/capture.fifo` (`GBT_CAPTURE_FIFO` overrides the path); raw s16le, mono,
16 kHz PCM is written to it. Opening it for reading while the bridge is running starts a session:
the bridge selects the card's `headset-head-unit-cvsd` profile by default
(`GBT_CAPTURE_PROFILE` overrides), finds the speaker's `bluez_input` source and runs
`pw-record --target=<source> --rate 16000 --channels 1 --format s16 -` into a private raw pipe,
through `netaudio meter <stream-status>.capture.level` and into the listener pipe. The meter
forwards the audio bytes unchanged and publishes the capture content level: `capture_rms` is
the root mean square of the s16 samples in the last half-second window (0..32768, so a
digitally silent microphone is 0) and `capture_nonzero_share` is the integer percent of those
samples that were not zero (0..100). Both fields are null when capture is not flowing or the
level reading is missing, malformed or older than 3 s, so a flowing but silent microphone is
visible in `stream-status` instead of only `capture_flowing: true`. Closing the
pipe ends the capture process and restores the `a2dp-sink` profile; the normal playback monitor
keeps the stream on the speaker sink across the profile change and reconnect, so the speaker is
never left unplayable. While a capture listener is attached the card is in the HFP profile, so
playback during capture uses the narrowband HFP output sink; the bridge does not switch back to
`a2dp-sink` behind an open FIFO because that removes the HFP capture source and ends the
session. A listener that wants A2DP playback closes the FIFO first and reopens it after. The
bridge keeps the FIFO write descriptor open from listener open to
capture end and probes for an attached reader with a zero-byte non-blocking open every 0.1 s
(`dd oflag=nonblock`, which fails with `ENXIO` once the last reader closes), so no bytes are
injected into the audio stream. When the reader is gone the waiter stops `pw-record` with TERM
and escalates to KILL after one second even when the recorder ignores `EPIPE` or TERM, and a
listener that closes early is never reported flowing. A mid-session source id change or a
transient source gap keeps the listener attached: the waiter stops the current recorder
without closing the FIFO writer, `capture_flowing` goes false (and `capture_error` is
`no_capture_source` during a gap), and the recording restarts on the new source without
restoring `a2dp-sink`. If the card profile is reset to
`a2dp-sink` from outside the bridge mid-session (for example after an SCO link drop), the bridge
observes that the card left the capture profile and re-selects it so capture resumes without the
listener closing. When the card profile read is temporarily unreadable and no capture source is
present, it makes at most three blind attempts per reset, so a transient `pactl` failure does not
strand the card until the listener reconnects.
On startup it reaps a capture process left by a killed bridge (pidfile
`<stream-status>.capture.pid` records the capture waiter's own PID, not the bridge exit's; the
waiter kills its `pw-record` child immediately with KILL on TERM, and the reaper waits up to three
seconds for the waiter to exit before KILLing the waiter) and, whenever no listener is attached, restores
`a2dp-sink` from the card's observed active profile, so `kill -9` during a capture does not
leave the speaker stuck on the capture profile. An unreadable active profile is UNKNOWN: the
bridge tries one bounded `a2dp-sink` restore at each bridge start and after each capture
session ends (not every monitor tick), so a card stranded by `kill -9` is not left unplayable.
That budget resets only on a real capture-session end (the listener closing mid-capture); a
FIFO waiter that exits because its reader closed before recording started does not reset it, so
a listener reopening the FIFO against a missing card does not repeat profile calls or the
journal line `audio: capture profile restore failed; profile unreadable, not retrying`. A
normal bridge stop (TERM or INT) also stops the
playback pipeline and capture waiter and restores `a2dp-sink` if a capture had switched the card.
Read it on the hub with, for example,
`cat ~/.config/goluboytooth/capture.fifo > "${TMPDIR:-/tmp}/room.raw"` (one listener; the pipe is
not broadcast; a multi-hundred-MB sample under `/tmp` stalls the root drive, so keep it on the spare one).
The JSON stream status adds `capture_device` (numeric PipeWire source id of the speaker's
`bluez_input`, or null), `capture_target` (the FIFO path, or null when the target could not be
created), `capture_flowing` (true only while the capture process has been observed alive with a
matching source; a just-started or failed process is never reported flowing), and `capture_error`
(null when idle or healthy, otherwise `capture_target_failed`, `profile_switch_failed`,
`no_capture_source`, or `capture_failed`), `capture_rms` and `capture_nonzero_share` (the
capture content level from `netaudio meter`; null when capture is not flowing or the reading is
stale). As with the rest of the file, a missing status file or
one whose `written` timestamp is older than 30 seconds is UNKNOWN/RED for capture state too.
The user manager has linger enabled, so the enabled units start on hub boot without a login.

Desired state can be edited live in `~/.config/goluboytooth/devices.json`; `"wanted": false`
leaves the speaker alone, and leaving the field out (or removing it) means `true`, without
restarting the service. A file the loop cannot read is not "no speaker": the loop prints
`UNKNOWN` and touches no link until the file parses again.

### Verify without radio (safe now)

Check the receiver/sender path on loopback; status `connected` lets the bridge drain, and no
speaker is touched. The sent pattern is 3840 `A` bytes (one 20 ms chunk): the receiver buffers a
60 ms lead before starting playout and flushes a shorter tail after 60 ms of quiet, so removing
zeros leaves exactly the 3840 `A` bytes if the sender worked. A sender pause longer than that
flush keeps its later datagrams: before a full lead arrives, playout never advances the sequence
over silence, so the next datagram continues after the flushed bytes instead of being dropped. The
same holds after playout has started: an empty ring underruns with counted silence without moving
the sequence, so a mid-stream sender pause longer than 60 ms keeps the audio sent after it.
A separate sender that starts a new clip at sequence 0 after at least 20 ms of quiet also works
even when the previous clip is still buffered: both play, the old clip first. The sender paces by
bytes sent, so a real audio stream goes at 1x (one datagram every 10 ms).
Run it with:

Use a free port, not 47990: on the hub, when the speaker sink exists, the running audio service
already listens there, and the receiver exits 1 with
`netaudio: cannot bind the receive address (in use or unavailable)` on stderr (when the bridge
has had no speaker sink since it started, nothing listens on 47990; if the sink was lost after
the receiver started, 47990 stays bound and answers NOT-READY). The ports below (47992, 47991) are
only examples; if one is still busy, pick another. `netaudio receive` exits on SIGTERM, but the
port can stay bound for a moment after `kill`, so a rerun right away may fail to bind: wait a
second or pick another port. After a kill that raced an in-flight send, the old receiver kept the
port for longer (observed 2026-12-17): then `pkill -f 'netaudio receive 127.0.0.1 47992'` or use
another port.
```sh
tmp=$(mktemp -d)
printf 'connected\n' > "$tmp/status"
zig-out/bin/netaudio receive 127.0.0.1 47992 "$tmp/status" > "$tmp/out" &
pid=$!
sleep 0.2
head -c 3840 /dev/zero | tr '\0' 'A' | zig-out/bin/netaudio send 127.0.0.1 47992
sleep 0.3
kill "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
# `kill` ends the receiver with SIGTERM, so `wait` reports 143 (128+15): expected, not a failure.
[ "$(tr -d '\0' < "$tmp/out" | wc -c)" -eq 3840 ] &&
  [ "$(tr -d '\0A' < "$tmp/out" | wc -c)" -eq 0 ] &&
  echo "connected: received the exact 3840 bytes once" ||
  echo "connected: FAILED: $(wc -c < "$tmp/out") bytes; if the receiver said it cannot bind, pick another port"

# With any other status the receiver must emit nothing at all (separate port: 47992 may still be
# releasing from the killed process). The sender now also exits 1 with `netaudio: route not ready`
# on stderr instead of streaming into a route that is not ready; capture that stderr and check
# the exit code too. The error file is checked too: a receiver that died at start
# (e.g. cannot bind the receive address) emits nothing either, so an empty output alone proves nothing.
printf 'not-connected\n' > "$tmp/status"
zig-out/bin/netaudio receive 127.0.0.1 47991 "$tmp/status" > "$tmp/none" 2> "$tmp/err" &
pid=$!
sleep 0.2
head -c 3840 /dev/zero | tr '\0' 'A' | zig-out/bin/netaudio send 127.0.0.1 47991 2> "$tmp/sender-err"
send_rc=$?
sleep 0.2
kill "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
if [ ! -s "$tmp/none" ] && [ ! -s "$tmp/err" ] && [ "$send_rc" -eq 1 ] &&
  [ "$(cat "$tmp/sender-err")" = "netaudio: route not ready (speaker link is not connected or its status is stale)" ]; then
  echo "not-connected: emitted nothing; sender exited 1 with the documented route line"
else
  echo "not-connected: FAILED: $(wc -c < "$tmp/none") bytes of output; $tmp/err starts: $(head -n 1 "$tmp/err"); sender rc=$send_rc stderr: $(cat "$tmp/sender-err")"
fi
rm -rf "$tmp"
```

## Other computers (including the iMac)

Build the sender from this repository. On the iMac, with Zig 0.17.1 installed:

```sh
zig build -Doptimize=ReleaseSafe
```

Or cross-compile on the hub for an Apple Silicon Mac:

```sh
zig build -j2 -Doptimize=ReleaseSafe -Dtarget=aarch64-macos
```

Keep `-j2` (or `-j1`): on the hub's 2 cores, Zig 0.17.1's default job count stalled the
cross-build for more than 2 minutes with no output, while `-j2` finished in about 30 s and `-j1`
in about 48 s from a cold cache. Re-run on 2026-12-19: it finished in 28 s and produced a
`Mach-O 64-bit arm64 executable`. The build produces all four executables; only `netaudio` is
needed on the Mac.

Then copy `zig-out/bin/netaudio` to the iMac. The sender reads raw s16le, 48000 Hz, stereo from
stdin and sends to the hub's UDP port 47990 (use the hub's numeric LAN address, `HUB_IP`).

Before reading stdin, `netaudio send` asks the hub whether its route is ready: it sends an
8-byte `GBTREADY` control datagram (never fed to the audio bridge) and retries every 200 ms for
at most 5 seconds. The receiver answers `READY` only when its link-status file is fresh and
`connected` (the same rule it uses before draining), and `NOT-READY` otherwise. A healthy route
then streams and exits 0 at EOF. Failure exits 1 with one stderr line:
- `netaudio: invalid or unresolvable HOST` when HOST is not a numeric IP address (names such as
  `localhost` are not resolved).
- `netaudio: cannot open a UDP socket` when the local sender socket cannot be created.
- `netaudio: route not ready (speaker link is not connected or its status is stale)` when the
  receiver answers `NOT-READY`.
- `netaudio: hub unreachable or route not ready (no reply within 5s)` when the hub is down, no
  receiver answers within the bounded wait, or a send fails (no route, wrong address family,
  broadcast denied). Send errors during the probe are retried until the 5-second bound; a send
  that fails while streaming ends with the same line and exit 1.
- `netaudio: input is not whole s16le stereo frames` when stdin is not a multiple of 4 bytes.

An invalid PORT (on `send` or `receive`) or receive ADDR prints the usage line
`usage: netaudio send HOST [PORT] | netaudio receive ADDR PORT STATUS_FILE | netaudio volume [0..100] | netaudio meter LEVEL_FILE`
and exits 3. On `send` the PORT argument is optional and defaults to 47990; a port is 1 to 65535
(0 is refused on both `send` and `receive`). An invalid or
unresolvable HOST on `send` is not a usage error: it exits 1 with
`netaudio: invalid or unresolvable HOST` (listed above). `netaudio volume` with a value that is
not an integer from 0 to 100 (no leading zeros) prints `netaudio: volume must be an integer from 0 to 100` on
stderr and exits 2; if the volume file cannot be written it prints
`netaudio: cannot write volume file: <error>` and exits 2.
`netaudio meter LEVEL_FILE` copies stdin to stdout unchanged and atomically replaces `LEVEL_FILE`
with the latest half-second window's content level; if `LEVEL_FILE` cannot be written it is
ignored and the command still copies and exits 0, so a failed meter write shows up only as a
missing or stale level file. `netaudio meter` with no path or an extra argument prints the usage
line and exits 3.

The probe is a startup check; a link gap after audio starts is still buffered by the hub, so a
short gap loses no audio and does not stop the sender.

Play a local file:

```sh
ffmpeg -i song.mp3 -f s16le -ar 48000 -ac 2 - | ./netaudio send HUB_IP 47990
```

Send the Mac's system audio: install BlackHole 2ch and ffmpeg (owner action), route output to
BlackHole, then:

```sh
ffmpeg -f avfoundation -i ":BlackHole 2ch" -f s16le -ar 48000 -ac 2 - | ./netaudio send HUB_IP 47990
```

On a Linux desktop, capture the current default output's monitor without changing the default
(PipeWire 1.0.5's `pw-cat` has no `--raw`; `s16` comes from `--format`, and the trailing `-` is
required or it fails with "filename or - argument missing"):

```sh
pw-cat --record --rate 48000 --channels 2 --format s16 \
  --target "$(pactl get-default-sink).monitor" - | ./netaudio send HUB_IP 47990
```

An idle sink produces no monitor data, so a silent desktop records 0 bytes until something plays.

### Windows computer

Build the sender on the hub (no Windows toolchain is needed):

```sh
zig build -j2 -Doptimize=ReleaseSafe -Dtarget=x86_64-windows --prefix zig-out/windows
```

The file is `zig-out/windows/bin/netaudio.exe` (PE32+ x86-64, Zig standard library only; verified
on the hub 2026-12-19, about 27 s). Copy it to the Windows box. That machine never pairs with the
speaker and needs no Bluetooth setup; it sends raw s16le, 48000 Hz, stereo UDP to the hub's
numeric LAN address on port 47990.

The readiness probe and the receiver bound each wait with a concurrent blocking receive that is
canceled at the deadline, because Zig 0.17.1's Windows I/O backend does not support a timed UDP
receive (`error.ConcurrencyUnavailable`). The cross-build is checked; running the sender on
Windows is not.

From a `cmd.exe` window (not Windows PowerShell 5.1, whose native pipeline can corrupt binary
data), play a file or capture through it:

```bat
ffmpeg -i song.mp3 -f s16le -ar 48000 -ac 2 - | netaudio.exe send HUB_IP 47990
```

For a microphone, name the DirectShow input device (for example `audio="Microphone"`); for
system audio use a loopback source that exposes itself as an input, such as Stereo Mix or a
virtual cable:

```bat
ffmpeg -f dshow -i audio="Microphone" -f s16le -ar 48000 -ac 2 - | netaudio.exe send HUB_IP 47990
```

The 5-second readiness probe and the five one-line stderr failures are the same as above. The
cross-build and its PE32+ x86-64 console output are checked by the no-radio tests
`windows sender cross-builds to a PE32+ console executable` and
`bounded receive times out on silence and receives a datagram`; playing from a real Windows
machine is unrecorded (owner exercise, row 4.7).

Verify a client without the speaker: run the hub loopback check above replacing the sender with
the client pipeline pointing at the loopback receiver's port (the example uses 47992, a free
port), never 47990: while the hub audio service runs, 47990 is the live house bridge and would
play the audio to the speaker, and with no speaker sink the sender exits 1 (at once with
`netaudio: route not ready (speaker link is not connected or its status is stale)` when the
receiver was already bound, or after 5 seconds when no receiver is listening).

## Hardware verification (on the real speaker)

1. Start both units as above; `journalctl --user -u goluboytooth` must show `speaker: connected`
   within 30 seconds and `cat ~/.config/goluboytooth/link-status` must say `connected`. Confirm
   `pactl get-default-sink` is unchanged. The status file is only the connect loop's last pass: it
   stays `connected` while the loop is stuck, so also check that its modification time is recent
   (the loop rewrites it every pass), that the loop process is alive, and that `bluetoothctl info ADDR`
   (with the speaker's address from `~/.config/goluboytooth/devices.json`) still shows the speaker
   connected.
2. Play a short sound from another computer with the sender; sound must come from the speaker and
   not from the hub's default output.
3. Speaker power-cycle (row 2.6): switch the speaker off, wait for `UNKNOWN (unreachable)`, switch
   it on; it must be back within 30 seconds and the next sound must play with no computer action.
4. Hub reboot (row 2.7): reboot the hub; after boot both user units must be active, the speaker
   connected and sound resumes with no action on any computer.
5. `bluetoothd` restart (row 2.8): `sudo systemctl restart bluetoothd`; the loop must reconnect
   within 60 seconds and sound must resume. If the journal shows `adapter_off` and stays there,
   check `AutoEnable=true` in `/etc/bluetooth/main.conf`.
6. Short link gap (row 4.1): while sending, switch the speaker off for a few seconds (less than
   the 5-second buffer) and on again; the buffered audio should continue without a skip.
7. Capture (row 4.5): with the units and status `connected`, start `cat
   ~/.config/goluboytooth/capture.fifo > "${TMPDIR:-/tmp}/room.raw"` and speak near the speaker;
   check that `capture_rms` and `capture_nonzero_share` are nonzero, that playback
   remains linked to the speaker sink after the profile switch, and that `room.raw` contains
   non-silent speech (not just the ~0.5 s startup transient). Stop `cat`; the bridge logs the
   profile restore and `stream-status` returns to the idle/null capture fields.
8. Silent-stream experiment (row 3.1): does continuous silence stop the speaker's idle power-off?
  First make sure the capture writer is running: it is a root `btmon` unit that aborted on
  2026-12-17T07:16Z and was not restarted, and without it the experiment records nothing
  ([the report](baseline-report.md) has the details). Check it the same way the report does: the
  newest record in `.mishe-tauftauf/private/captures/*.btsnoop` must be minutes old, not hours.
  Then, with the units started and the status `connected`, feed pure silence from
  the hub to the audio service for longer than the longest baseline link (the last one was up
  11 h 24 m when the capture ended, so e.g. 12 hours; the sender paces by bytes sent, so
  `cat /dev/zero` is paced at the audio rate):
  `timeout 12h sh -c 'cat /dev/zero | zig-out/bin/netaudio send 127.0.0.1 47990'`. Then run
  `zig build drops -- .mishe-tauftauf/private/captures/*.btsnoop` and compare the last link's
  uptime with the baseline. A link that stays up for the whole silent window supports "yes"; a
  `0x13` drop during the stream shows silence does not prevent idle power-off, and its uptime is
  the recorded answer. The stream is silent, plays only to the speaker sink, and must leave the
  default sink unchanged.

Record each observation in `docs/acceptance.md` by the owner or breaker; rows 2.7 and 2.8
stay `owner` until a person performs them on the real speaker (row 2.6 was verified on
2026-12-25: the speaker returned at 14:14:19Z after 23 h 22 min unreachable, both units and
their installed binaries untouched since 2026-12-24 16:27/16:37Z, and audio was flowing to the
speaker sink again with the default sink unchanged).
