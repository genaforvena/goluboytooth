# Design

## Goals

1. Nobody has to care what is connected to what.
2. Crash-only: no behaviour relies on a particular connection staying alive. Every failure ends in
   the same recovery path, with no human.
3. The house's audio substrate: every mic and speaker on a home machine is reachable by name,
   whether it is on Bluetooth, a cable or the network (owner, 2026-12-31 and 2027-01-01).
4. Callers say what they want, not which device: "play this", "record what is there". A device name
   is an optional override (owner, 2027-01-01).

## Milestones

1. **Bose as Mishe's mouth and ears** — Mishe's `speaker` role speaks and acknowledges through
   the hub, and the bridge owns a usable Bose capture path that keeps the speaker playable and
   publishes its capture state (rows 4.1–4.5 verified; the restore bound is cleared when a
   capture session starts and when its waiter is reaped after an early close; fake-harness
   tests cover retry after failed blind re-select, a second unreadable reset, both lying
   successes and early close after a startup restore).
   Live HFP speech on this host carried room audio on 2026-12-21 with `headset-head-unit-cvsd` (the
   default); `headset-head-unit-msbc` delivered comfort noise instead, not room speech.
2. **Any Wi-Fi computer plays to the speaker** — no Bluetooth setup on the sender, including
   Windows (`netaudio.exe`, row 4.6 verified by cross-build and bounded-receive tests; playing
   from a real Windows PC is row 4.7, owner; the UDP protocol is row 4.1).
3. **House audio in and out, first slice: record** — from the Mac, `gbt rec bose mac` records both
   mics until Ctrl-C and leaves `bose.wav` and `mac.wav` in the current folder (rows 8.1–8.5).
4. **Any number of mics** — `gbt ls` says what is present and `gbt rec` records all of it (rows
   9.1–9.3).
5. **Takes** — singing and guitar, one mic each, lined up without an editor (rows 9.4–9.6).
6. **Phones as mics** — a short trial first; a failure blocks nothing else (row 9.7).
7. **Speakers** — `gbt play` picks one, `--all` uses every one (rows 9.8–9.9).

## The boundary

gbt knows mics and speakers: which exist, which are present, playing, recording, multi-track takes
and alignment. It does not decide when or why to record or speak, does not understand or produce
speech, does not send or delete recordings and holds no privacy policy. Those belong to its callers
(Mishe is one). A person with no caller program running can use all of it.

Every function is a CLI command: text arguments and output, an exit status, audio through pipes and
files. A voice interface is another caller that ends up running these commands.

One always-on hub owns the devices and the commands are thin clients of it, so several callers can
use one mic at once. Each device type is an adapter (Bluetooth, local sound card, Mac over SSH,
phone) offering a mic, a speaker or both. Adding a device is a site-file entry, not a new command.

## House audio


Endpoints are names (`bose`, `mac`) mapped to real devices in the site file; no address or host name
goes into git. The site file's `endpoints` object maps each name to its source (`{"source":
"capture"}` for the hub's shared capture FIFO subscriber, `{"source": "pipe", "path": "..."}` for
a stream fed into a FIFO or pipe). On the hub, `gbt rec NAME...` writes `NAME.wav` (16 kHz mono
s16le) for each named endpoint until Ctrl-C, rewriting the RIFF header after every block so the
file is playable even after `kill -9`; an unknown name, an absent path or a source that delivers
no non-zero samples is named on stderr and makes the command exit 1 after the other endpoints
have recorded. The hub owns each shared mic once and hands a copy to everyone who asks, so a
recording never takes Mishe's ear away: the existing capture FIFO stays and becomes one consumer
among several. Raw recordings are separate files, one per mic, starting
within 0.5 s of each other. Mixing and live listening are out of scope.

A recording is crash-only like the rest. A mic is open only while somebody is asking for it: when
the client, the hub or the connection dies, the recorder on every machine stops by itself, and the
files written so far are playable. A missing or silent endpoint is reported by name and the others
carry on; silence is never reported as a good recording.

### Next: several mics, takes, speakers (rows 9.x, not built yet)

Several inputs and several outputs run at the same time. `gbt ls` lists every configured endpoint as
present, missing or unknown, with the reason. `gbt rec` with no name records every present mic. Each
recording also writes a take file giving every audio file's endpoint and start time, and never
overwrites an earlier file. A mic that vanishes does not disturb the others; if it returns it starts
a new file with its own start time.

`gbt align TAKE` writes aligned copies: it finds the offset and clock drift between files from a clap
or from sound both mics picked up, and pads gaps there. Raw files are never rewritten. Without a
reliable match it says so and writes no aligned copy.

`gbt play` reads audio on stdin and sends it to one speaker: the first working one in the preference
order in the site file. `--to NAME` overrides, `--all` uses every present speaker. Every command says
which devices it used. If the speaker vanishes, `play` carries on with the next best and says so; with
none left it exits non-zero.

When the hub dies, commands exit non-zero and remote recorders stop by themselves; a remote mic needs
a heartbeat or timeout so a silently dropped network cannot leave it open. The hub restarts knowing
nothing and observes. No half-finished take is resumed.

Tests use fake devices, including `kill -9` of a command and of the hub, and generated recordings with
a known offset and drift for `align`. Whether real sound is usable and a real mix lines up by ear is
the owner's check.

The Bose mic is phone quality (HFP), and opening it lowers the speaker's playback quality until the
last listener closes.

The Mac is macOS 10.13.6 with `clang` and `swiftc` but no ffmpeg or sox. Its recorder is Zig if Zig
can produce a binary that runs there without downloading an SDK; otherwise it is one small C file
built on the Mac by its own `clang`, and that is the written reason for the exception. Zig 0.17.1 on
the hub bundles only Darwin's `libSystem` stub and libc headers, not the AudioToolbox framework or
macOS SDK headers, so the recorder is `packaging/mac-recorder.c`, built on the Mac with its own
`clang` (AudioQueue, raw s16le mono 16 kHz on stdout).

## Model

- **One owner per radio link.** A hub box pairs with each peripheral once and keeps the bond.
  Computers never pair; they use the device over the network. Moving a device between computers is a
  routing change, not a reconnect.
- **Only two things are durable:** bonding keys, and the desired state ("this speaker is available
  to the house"). Everything else is rebuilt from observation.
- **Reconcile, do not sequence.** A loop compares desired with observed and fixes the difference. It
  holds no memory it cannot rebuild, so killing it is a normal event. There is no shutdown path.
- **Every failure is evidence.** Link traffic is recorded; each disconnect has a reason code; each
  distinct failure becomes a test that runs without hardware.
- **Peripherals see an ordinary host.** Compatibility is at the protocol level.

## Language

Zig (0.17.1), from the start: one static binary, explicit memory and errors, no runtime. Standard
library only; a dependency needs a written reason here. Talking to BlueZ means speaking D-Bus, which
the standard library does not do, so we write the small client we need. Python stays only in
`checks/`, which belongs to the plant's machinery, not the product.

## Order of work

1. Measure: record the speaker on stock Linux (BlueZ), and report every drop with its reason.
   Do not reconnect by hand or by code during the first 24 hours, so the baseline is honest.
2. Reconcile over BlueZ: speaker reachable means speaker connected.
3. Break it on purpose: kill, reset, restart, silence. Fix what does not come back.
4. Network audio into the hub, buffered across link gaps.
5. Only where recorded failures show BlueZ is the cause: our own host stack on a dedicated dongle,
   written in Zig. Google's Bumble (Python) is a reference to
   compare behaviour with. Not before.
6. Keyboard. Needs an answer for typing before an operating system is up.

## The 30 second budget

A bonded speaker does not announce itself, so the loop finds it by trying. An observation is given up
after 2 s, a connect after 10 s, and the loop pauses 5 s between passes. When the speaker comes into
range just after a try started, that try fails (10 s), then comes the pause (5 s) and a pass that
observes (2 s), connects (10 s) and observes again (2 s): 29 s in all. A pass that finds a stale
link and tears it down counts its observation and teardown against that same 10 s connect budget
from the observation's start, so it too finishes in 10 s and leaves the same 29 s for the speaker
that is already in range when the pass starts. A `Connect` refused because an earlier attempt is
stuck in the radio (`InProgress` or `Busy`, with the link still reported not connected) is
cleared with `Disconnect` and retried in the same pass; the refused call, the `Disconnect` and
the retry all share the one 10 s connect deadline. A retry that reached the radio and is
still unanswered at that deadline may be landing, so it does not fail the pass into
another pause: the pass's post-connect observation polls until it sees the link or the
pass's observe + connect + observe budget ends (using whatever the earlier observation and
connect did not spend), spacing its looks so the last one finishes inside that budget even
when a look is slow, reports a link that came up just after the deadline as connected,
and otherwise reports the link-down the pass last observed (including the observation
before connect, so even a first poll look hung at the deadline is link-down, never
UNKNOWN), inside the 29 s worst case. A `Disconnect` that itself consumed the whole deadline left no retry in flight, so
the pass reports unreachable at once without polling. A
timed-out `Connect` is not remembered across passes: the next link-down pass sends `Connect`
directly, so a stale `Disconnect` cannot hang and
starve it; if the earlier attempt is still stuck, BlueZ refuses it (`InProgress` or `Busy`) and
the same pass clears it and retries. Each pass reads BlueZ's object tree once: `connect` reuses
the pass's observation. A link-down `Connect` gets its own full 10 s deadline from the connect
call's start; a preceding observation does not cut a slow valid attempt. So from the moment the
speaker becomes reachable, a failed try has at most 10 s left, the pause is 5 s, and the next
pass observes (2 s), connects (10 s) and observes again (2 s), finishing within 30 s
(`reconcile.run` worst case: 29 s). The loop also has to report the link within that
time; a pass reports right after it finishes, so the worst case is 29 s. There is no room for a
growing back-off: the fixed pause is the bound on retries. "Backed-off" therefore means no more
than one try per pause, however fast BlueZ fails. A speaker that cannot be reached is shown as
`UNKNOWN (unreachable)`: off, out of range and busy look the same.

## Limits

- A speaker that has switched itself off cannot be woken over Bluetooth, as far as we know. Whether
  a silent audio stream keeps it on is an open experiment.
- The radio chip's firmware stays closed.
- One hub is a single point of failure.
- Keystrokes on a network must be encrypted and authenticated.
