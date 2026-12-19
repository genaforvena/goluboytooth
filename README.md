# goluboytooth

*"Goluboy" is Russian for light blue.*

Bluetooth that nobody has to think about. The speaker and keyboard belong to the home, not to
whichever computer happened to pair with them last. One always-on box holds the pairings; other
computers reach the devices over the network. Every connection is disposable: anything may be
killed, reset or switched off, and the system comes back without a human.

**State:** the first half works, the rest waits for hardware. A Bose SoundLink Revolve is paired
with a Linux box that keeps it connected; its 24-hour link baseline is recorded (see
[the report](docs/baseline-report.md)). No recording has been made since 2026-12-17 07:16Z, so
the link's history after that is mostly UNKNOWN: `bluetoothctl info` shows whether it is connected
right now, but not how long it has been up. The connect loop's journal is the one exception: it
printed `UNKNOWN (unreachable)` at 2026-12-18 21:11Z and `connected` again at 21:14Z (3 minutes),
again `UNKNOWN (unreachable)` at 2026-12-19 09:33Z with `connected` 16 s later, and again
`UNKNOWN (unreachable)` at 2026-12-19 21:36Z with `connected` at 21:41Z (4 m 38 s; the loop was
restarted at 21:37Z while the speaker was away, and the audio service logged the speaker sink
lost at 21:36:31Z and the stream linked to it again at 21:41:12Z). The loop restored after each
of the three gaps. Checked 2026-12-19 23:17Z: the connect loop process is alive and rewrites its
status every pass (`~/.config/goluboytooth/link-status` modified seconds earlier, `connected`),
and `stream-status` reports `linked` and `flowing` on the speaker sink. That is live evidence the
link is up now; the capture gap still hides its history.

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
  listed in [Deploying](docs/deploy.md). The datagram format is in `src/netaudio.zig`.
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
