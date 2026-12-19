# Speaker link baseline report

Report for row 1.2. It covers the uninterrupted 24-hour baseline of the real speaker, recorded
with stock Linux and BlueZ, with no audio streamed and nobody reconnecting it by hand or code.
The recording itself stays in the site home because it contains the bonding key; this public
report has no device address.

The captures end at 2026-12-17T07:16:17Z and nothing has recorded since, so the speaker's state
after that is UNKNOWN here. The capture writer did not stop because the speaker left: `btmon`
aborted at 07:16:17Z with `*** buffer overflow detected ***: terminated`, and
`gbt-btmon.service` then failed with `core-dump` and was not restarted (a transient unit; only a
person with root can start it again). The hub's connect loop holds the speaker as of
2026-12-17 04:33Z, but `~/.config/goluboytooth/link-status` is only its last pass: it stays
`connected` even when the loop is stuck or when the link dropped and came back between two
passes (2026-12-19 09:38Z, see below). A recent modification time proves the loop is alive
(it rewrites the file every pass); the file alone is not evidence for rows 2.6–2.8 or 3.1.

## Coverage

- Captures: `bose-20261216T0324Z.btsnoop` (2026-12-16T03:24:05.528Z to 2026-12-16T03:26:30.331Z)
  and `bose-20261216T0329Z.btsnoop` (from 2026-12-16T03:29:37.788Z). The second file kept recording
  after the baseline and now holds records to 2026-12-17T07:16:17.005Z; the baseline itself ends
  when the 24-hour window closes at 2026-12-17T04:27:47.968Z.
- Combined baseline span: **25 h 03 m 42 s**, 2026-12-16T03:24:05.528Z to 2026-12-17T04:27:47.968Z.
- The 3 m 07 s between the two files is UNKNOWN. Link 2 was open across it (connected 03:24:35 in
  the first file, ended 03:44:40 in the second), so its times rely on records on both sides. The
  second file alone spans 24 h 58 m 10 s, so the 24-hour requirement does not depend on the gap.
- `zig build drops -- .mishe-tauftauf/private/captures/*.btsnoop` produced the links below.
  A btsnoop capture has no end marker, so anything after the last record is UNKNOWN.

## Links and drops

| Link | Connected (UTC) | Ended (UTC) | Up for | Ended by | Gap to next connect |
|---|---|---|---|---|---|
| 1 | 2026-12-16 03:24:14.923 | 2026-12-16 03:24:20.253 | 5 s | `0x13` (remote user terminated) | 15 s |
| 2 | 2026-12-16 03:24:35.422 | 2026-12-16 03:44:40.858 | 20 m 05 s | `0x13` (remote user terminated) | 4 m 38 s |
| 3 | 2026-12-16 03:49:18.869 | 2026-12-16 04:37:41.883 | 48 m 23 s | `0x13` (remote user terminated) | 1 h 04 m |
| 4 | 2026-12-16 05:42:00.092 | 2026-12-16 06:56:24.493 | 1 h 14 m | `0x13` (remote user terminated) | 24 m 54 s |
| 5 | 2026-12-16 07:21:18.519 | 2026-12-16 08:44:39.042 | 1 h 23 m | `0x13` (remote user terminated) | 2 h 07 m |
| 6 | 2026-12-16 10:52:20.169 | 2026-12-16 12:28:06.185 | 1 h 35 m | `0x13` (remote user terminated) | 5 m 35 s |
| 7 | 2026-12-16 12:33:41.804 | 2026-12-16 17:36:15.884 | 5 h 02 m | `0x13` (remote user terminated) | 2 h 15 m |
| 8 | 2026-12-16 19:51:37.844 | still up at record end 2026-12-17 07:16:17.005 | 11 h 24 m | no drop recorded | — |

Totals: 8 links, 7 drops, every drop `0x13` (remote user terminated). Link lifetimes before the
speaker dropped went from 5 s to 5 h 02 m. The last link was up 8 h 36 m when the 24-hour span
closed and 11 h 24 m at the capture's record end, longer than any link the speaker had ended.

## What this means for row 3.1

With no audio sent, the speaker ended every completed link itself, at times spread from seconds
to five hours. That is the baseline the silent-stream experiment compares against: the longest
link the speaker had ended lasted 5 h 02 m, and the last link was already up 11 h 24 m when the
capture ended, so a silent link that stays up well past 11 h 24 m supports "silence stops idle
power-off"; a `0x13` drop during the stream answers "no", with its uptime as the result.

## Silent-stream experiment (row 3.1)

A silent stereo stream was sent to the hub's audio receiver starting 2026-12-17T04:39:32Z;
the sender's `timeout` exited at 12:39:32Z (rc=124). That did not end the input: the receiver
underruns with silence when the ring is empty, so `netaudio receive` kept writing silence to
`pw-play`. Re-measured 2026-12-19 10:35Z (over 2 s, `ps` shows both processes started
2026-12-17 20:11:37Z), the two processes' byte counters still grew at the audio rate
(`/proc/PID/io`: `netaudio` `wchar` 384,000 B in 2 s, about 192 KB/s, i.e. 48 kHz stereo s16),
with the audio unit active. The receiver had restarted once at 2026-12-17T20:11:35Z (journal:
`Terminated`, `playback stopped; retrying` then `speaker sink found`).

**The stream did not reach the speaker until 2026-12-19 11:29Z.** The witness checked the live
PipeWire sink-input at 11:29Z: from 2026-12-17 04:33Z the bridge's `pw-play` had been feeding
the hub's default S/PDIF sink (`iec958`), not the BlueZ speaker sink, and the speaker sink
volume was 43%. `pw-play --target=...` silently falls back to the default sink when the target
does not resolve at startup. On 2026-12-19 the receiver logged `WriteFailed` at 11:29:22Z, the
inner `pw-play` was killed at 11:29:54Z, a new receiver/player pair started at 11:29:56Z, and
the speaker volume was set to 100% around 11:31Z. Commit `1deacfb` (11:44Z) makes the bridge
set the speaker sink to 100%, check that each new sink-input is on the speaker sink, move it
there or restart the pipeline if it cannot; the service restarted at 11:44:40Z and logged
`audio: stream linked to the speaker sink`. So the speaker began receiving silence only at
2026-12-19 11:29:56Z (11:44:40Z with the verifying bridge); the earlier window is not a
silent-stream test at the speaker.

The connect loop prints only when its status changes; its journal shows the speaker was
`UNKNOWN (unreachable)` three times: 2026-12-18 21:11:50Z to `connected` at 21:14:54Z (3 m 4 s),
2026-12-19 09:33:13Z to `connected` at 09:33:29Z (16 s), and 2026-12-19 21:36:34Z to `connected`
at 21:41:12Z (4 m 38 s; the loop was restarted at 21:37:57Z during the gap). The inner
receiver/player pair was not restarted across the first two events (it restarted at 11:29:54Z,
after both). BlueZ's journal
shows a third, shorter disturbance at 2026-12-19 09:38:11Z (`ext_io_disconnected`,
`getpeername: Transport endpoint is not connected (107)`), followed a second later by Hands-Free
traffic and a new AVRCP input device at 09:38:12Z, while the connect loop's status stayed
`connected`. That reconnect fell between two loop status changes, so the loop's journal
undercounts drops. The first three disturbances happened while the stream was playing to
`iec958`, not to the speaker, so they are unaccompanied link drops and say nothing about whether
silence keeps the speaker on. The 21:36:34Z gap was different: the audio service logged the
stream linked to the speaker sink since 2026-12-19 19:05:20Z, then `speaker sink lost` at
21:36:31Z and linked to the speaker sink again at 21:41:12Z, so the speaker went away while a
stream was draining to it. The reason codes are UNKNOWN because the capture had already stopped
(only errno 107 was logged, not an HCI reason), and a silent stream alone does not prove the
speaker stayed on: the speaker may have been powered off or moved out of range.

The root capture writer, however, stopped at 07:16:17Z. The recording covers only
04:39:32Z–07:16:17Z of the sender's run (2 h 37 m), and during that part the stream was playing
to `iec958`, not the speaker; `zig build drops` reports
`UNKNOWN after 2026-12-17T07:16:17.005Z` for the second file. In that covered part link 8
(connected 2026-12-16 19:51:37.844Z) had no `0x13` drop and had been up 11 h 24 m, already past
the longest baseline link (5 h 02 m). The remaining 5 h 23 m before the sender exited, and
everything after it, have no capture records.

Why it stopped: a single long-running `btmon` file is what broke. Glibc's buffer check aborted
the writer at 07:16:17Z (`*** buffer overflow detected ***: terminated`) after roughly 28 hours
of capture, and the unit was not restarted. Restarting it restores evidence for a while; a
periodic restart of the writer (or a new capture file per day) would avoid the same abort again.

The row has no recorded answer: link-status and the service journal are not capture evidence,
and the speaker could in principle have dropped and reconnected during the uncaptured gap.
Row 3.1 is therefore `owner`: a person with root must restore the capture writer, then answer it
from the capture records (a `0x13` inside the silence window means "no" with its uptime; link up
with capture coverage through an end of silence means "yes"). The hub started writing underrun
silence to the speaker only at 2026-12-19 11:44:40Z (verified bridge), so restoring the capture
now observes that ongoing silent stream without starting a new run; to end the silence itself,
stop the hub audio unit (`systemctl --user stop goluboytooth-audio.service`, which runs
`gbt-audio` → `netaudio receive | pw-play`).
