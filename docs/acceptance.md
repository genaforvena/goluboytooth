# Acceptance

Status is one of `todo`, `landed` (builder, with a test), `verified` (breaker only), `owner`
(needs a person or hardware a mind does not have).

Milestones: **M1** is the Bose as Mishe's mouth and ears through gbt (the mouth path is rows
4.1–4.4, live for the `speaker` role; ears are row 4.5). **M2** is any Wi-Fi computer, including
Windows, playing to the speaker without Bluetooth setup (rows 4.1, 4.6 and 4.7).

| ID | Behaviour | Status |
|---|---|---|
| 0.1 | `tools/leakcheck.sh` rejects a device address, a capture file and a link key, and accepts ordinary code; it runs in the pre-commit hook and CI | verified |
| 1.1 | A dependency-free decoder in Zig reads a btsnoop capture and lists every connect and disconnect with its time and reason code; a truncated or unknown file is reported as such, never as "no drops" | verified |
| 0.2 | The leak check of row 0.1 is rewritten in Zig with the same cases; the Python file and its tests are deleted; hook and CI run the Zig one | verified |
| 1.2 | A report from at least 24 hours of the real speaker: each drop, its reason, how long it lasted, with no device address in the public text | verified |
| 2.1 | With the desired state set, a reachable bonded speaker is connected within 30 seconds; the loop is tested against a fake BlueZ | verified |
| 2.2 | `kill -9` of the loop at any moment: the service restarts it and it converges with no saved state | verified |
| 2.3 | Radio powered off and on: connected again within 60 seconds, unaided | verified |
| 2.4 | An unreachable speaker causes bounded, backed-off retries and a visible UNKNOWN, never a tight loop or a false "connected" | verified |
| 2.5 | Connecting the speaker never changes the box's default audio output | verified |
| 2.6 | The speaker switched off and on again: sound is back with nobody touching a computer; resolver for hardware exercise: operator (speaker power-cycle needs the physical device) | owner |
| 2.7 | The hub rebooted: the same; resolver: operator (rebooting the hub needs a person) | owner |
| 2.8 | Restart of `bluetoothd`: the same; resolver: operator (needs sudo/hardware access) | owner |
| 3.1 | Experiment: does a silent stream stop the speaker's idle power-off? Recorded answer with the capture's evidence (capture stopped at 2026-12-17 07:16Z; the sent stream played to the hub's default S/PDIF sink, not the speaker, until the bridge restarted at 2026-12-19 11:29Z and commit 1deacfb verified the speaker link at 11:44:40Z; the 21:11Z/09:33Z link gaps and brief 09:38Z disconnect happened with no stream at the speaker, the 21:36Z gap happened while the audio service had the stream linked to the speaker sink since 19:05Z, reason codes still unknown; needs root capture restored and a fresh silent run at the speaker; see [baseline-report](baseline-report.md#silent-stream-experiment-row-31)) | owner |
| 4.1 | Another computer plays to the speaker over the network without knowing it is Bluetooth; a link gap shorter than the buffer loses no audio | verified |
| 4.2 | Desired speaker volume is persisted in `~/.config/goluboytooth/volume` (default 60%, never reset to 100%), applied at stream start and reconnect, readable/changed live with `netaudio volume [0..100]` without restarting the bridge, and the logged applied value matches the sink | verified |
| 4.3 | The audio bridge publishes an atomically replaced machine-readable stream status file (write time, link word, speaker sink, actual stream sink / whether linked to the speaker sink, flowing or not draining, volume, last send/route error) that never claims a healthy route while the stream is on another sink; a stale timestamp lets a consumer mark it UNKNOWN; `link-status` stays for compatibility | verified |
| 4.4 | `netaudio send` exits non-zero with one documented reason line on stderr when the hub or route is down or not ready (or the hub publishes the last stream error in the stream status), with a bounded documented wait; healthy route exits zero | verified |
| 4.5 | The Bose is Mishe's ears through gbt: the bridge owns a documented capture path/target that carries usable room speech without leaving the speaker unplayable, publishes the capture device/target and whether it is flowing or failed in its status (missing or stale reads UNKNOWN/RED), and fake capture/playback harness tests show audio reaching the listener and speaker playback intact across sink loss and reconnect; a listener closing before recording starts and a kill -9 restart never leave the card on the capture profile or status falsely flowing | verified |
| 4.6 | A Windows sender needs no Bluetooth setup: `netaudio.exe` cross-builds from this repo with Zig (PE32+ console executable) and the documented Windows send command can stream to the hub; the readiness probe and bounded receive cancel at the deadline instead of using a timed UDP receive | verified |
| 4.7 | An actual Windows computer plays to the speaker through the hub and the playback is recorded (real Windows PC exercise) | owner |
| 4.8 | The connect loop CLI has a documented one-shot mode (`goluboytooth --once DEVICES.json [STATUS_FILE]`) that runs one pass, prints the speaker state and exits; it exits non-zero when `STATUS_FILE` cannot be written or `DEVICES.json` cannot be read or parsed (leaving `STATUS_FILE` untouched); with no arguments or extra arguments, or with any argument starting with `-` other than a leading `--once`, it prints usage and exits non-zero | verified |
| 4.9 | The audio bridge's machine-readable stream status names the bonded card's active profile and whether its `a2dp-sink` profile is available (null when the card or profile cannot be read), so a card that lost A2DP while the link stays up is observable from `stream-status`, not only stderr | verified |
| 4.10 | The audio bridge publishes the capture stream's content level in `stream-status`: `capture_rms` (0..32768 RMS of the s16 samples in the last half-second window) and `capture_nonzero_share` (integer percent 0..100 of nonzero samples), both null when capture is not flowing or the meter reading is missing, malformed or older than 3 s, so a flowing but digitally silent microphone reads RMS 0 instead of only `capture_flowing: true` | verified |
| 5.1 | Every distinct failure seen so far replays as a test with no radio | verified |
| 6.1 | Decision, from the recorded failures, on whether to replace BlueZ with our own stack; a raw-radio spike needs a dedicated dongle | owner |
| 7.1 | The keyboard belongs to the house too (needs its model and a plan for pre-boot typing) | owner |

## Which test replays which row

Run one with `zig test src/root.zig --test-filter "<name>"` (substring match; a filter that
matches nothing still prints `All 1 tests passed.`, so check the named test appears in the output).
This table is for a reader who has only README and docs/, so it names tests, not source lines.

| Row | Test name (as printed by the filter) |
|---|---|
| 0.1, 0.2 | `rejects address, capture and key`; `rejects spaced and BlueZ link keys`; `accepts ordinary code and placeholders`; `rejects a placeholder with a letter glued on`; `rejects an address in a file name without repeating it`; `rejects other spellings`; `accepts timestamps, UUIDs, hashes and hex dumps` |
| 1.1 | `lists connects, disconnects and failures`; `truncated, unknown, empty and lossy files are never clean` |
| 1.2 | `drops pairs each connect with its end, uptime, gap and reason tally`; `drops over many files pairs across files and tallies once` |
| 2.1 | `a reachable speaker is connected within 30 seconds…` |
| 2.2 | `kill at any step, then a fresh loop from the same world converges within 30 seconds` |
| 2.3 | `radio off then on: connected again within 60 seconds…` |
| 2.4 | `a speaker that never answers is tried at most once per pause…` |
| 2.5 | `connecting sends only BlueZ calls…` |
| 4.1 | `a link gap shorter than the buffer loses no audio`; `real UDP loopback: datagrams arrive, gap holds audio, output resumes in order` |
| 4.2 | `configured volume is applied at start and logged`; `a changed volume survives a forced pipeline restart`; `a malformed volume file falls back to the default speech volume`; `reconnect reapplies the persisted volume to the new speaker sink`; `a failed volume set is retried until the sink matches the desired level`; `mono HFP sink volume is read and reported during capture`; `volume control: parse, default fallback, and atomic replace` |
| 4.3 | `stream status reports the linked route, flowing state and fresh write time`; `stream status is not flowing for a stale or not-connected link`; `stream status never claims a healthy route when the move to the speaker fails`; `stream status shows the actual sink and refuses a healthy route when the speaker sink is lost`; `stream status treats non-numeric sink and input ids as absent`; `stream status ignores an out-of-range volume readback` |
| 4.4 | `sender readiness probe succeeds on a healthy route`; `sender readiness probe reports a route that is not ready`; `sender readiness probe times out within its bound`; `sender command streams on a healthy route and exits zero`; `sender command reports an invalid host with one line`; `sender command reports a not-ready route with one line`; `sender command reports a send error as the timeout line within its bound`; `sender command reports a silent hub with the timeout line within its bound`; `sender command rejects input that is not whole stereo frames with one line` |
| 4.5 | `capture listener receives room audio and status publishes the capture target`; `capture selects and reports the default CVSD profile and honors the override`; `capture keeps flowing and playback relinks across sink loss and reconnect`; `capture status reports a failed pipeline or missing source, never flowing`; `capture listener closing before pw-record starts restores playback and never flows`; `kill -9 during capture then restart reaps the orphan and restores playback`; `capture profile restore tries once when the card profile is unreadable`; `capture listener closing mid-capture restores playback with unreadable card profile`; `capture listener closing mid-capture stops a recorder that ignores EPIPE and restores playback`; `capture listener closing mid-capture kills a recorder that ignores TERM and restores playback`; `kill -9 during capture with a recorder that ignores TERM then restart reaps the orphan and restores playback`; `kill -9 restart tries once to restore an unreadable card profile`; `mid-session capture source id change keeps the listener attached`; `mid-session capture source gap keeps the listener attached and resumes`; `mid-session source gap during waiter poll restarts the recorder` |
| 4.6 | `windows sender cross-builds to a PE32+ console executable`; `bounded receive times out on silence and receives a datagram`; `sender command streams on a healthy route and exits zero` |
| 4.8 | `one pass reports once without sleeping`; `one pass returns a failed report`; `one-shot and loop arguments are parsed, bad arguments are refused`; `a status file that cannot be written is an error`; `one pass with an unreadable site file fails without touching the status file` |
| 4.9 | `stream status names the card profile and reports when a2dp-sink is unavailable` |
| 4.10 | `capture status reports content level, silent mic and stale reads honestly`; `capture status ignores a malformed level file and keeps the bridge alive`; `capture meter computes rms and nonzero share across split reads` |
| 5.1 | 18 test blocks in `src/btsnoop.zig` carry a comment naming a role or a date (17 name `Breaker`, `Builder` or `Novice`, including the lowercase `builder's attack` in `drops never calls an open link ended, and damaged input stays UNKNOWN`; one is date-only: the test `the speaker ends a link itself, remote user terminated, and the next connect is listed`, whose comment says `Replays the failure in the 2026-12-16 03:24 recording`), counted over whole test blocks, so a comment anywhere inside a test counts for it; three further blocks have a comment with neither a role nor a date: `drops over many files pairs across files and tallies once` says `A per-file report called the link still-up in a and up=unknown in b, with two totals`, `drops over many files does not double a same-file controller close` says `Synthesizing both pairs the file-b link twice: a spurious controller-closed with up=unknown and drops=3`, and `a cut between records never reads as covering what was cut off` says `The disconnect at second 9 is lost; the output must stop its claim at second 1`; and 12 tests are named `breaker…` (11 `breaker: …` in `src/netaudio.zig`, one `breaker fuzz: …` in `src/btsnoop.zig`). A `--test-filter` also matches the root test, which matches every filter, so `breaker` prints `All 13 tests passed` and `btsnoop` prints `All 29`. All of these run with no radio, under `zig build test` |

