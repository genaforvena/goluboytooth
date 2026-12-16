# goluboytooth

*"Goluboy" is Russian for light blue.*

Bluetooth that nobody has to think about. The speaker and keyboard belong to the home, not to
whichever computer happened to pair with them last. One always-on box holds the pairings; other
computers reach the devices over the network. Every connection is disposable: anything may be
killed, reset or switched off, and the system comes back without a human.

**State:** just started. A Bose SoundLink Revolve is paired with a Linux box and its link is being
recorded. The first code
lists the drops in a recording: `zig build btsnoop -- FILE...`. The per-link report (how long each
link lived, why it ended, the gap before the next, distinct reasons) is
`zig build drops -- FILE...`; over several files it pairs links across file boundaries and tallies once; run it on the long capture once 24 hours of it exist for row 1.2. A second computer can play to the speaker over the network (UDP datagrams of `seq + s16le`, see `src/netaudio.zig`) without knowing it is Bluetooth; a link gap shorter than the 5 s buffer loses no audio.
The connect
`{"speaker": {"address": "..."}}`, and `"wanted": false` leaves the speaker alone. The hub
installs both the connect loop and the network audio receiver with `tools/install-hub.sh`; other
computers run `netaudio send HUB_IP 47990` on raw stereo s16le 48 kHz audio. The connect loop has
not connected a real speaker yet (the 24-hour baseline ends 2026-12-17T03:30Z), and the hub units
must not start before then. See [Deploying](docs/deploy.md) for exact hub, iMac/Linux client and
post-baseline hardware commands.

- [Design](docs/design.md): what we are building and why
- [Acceptance](docs/acceptance.md): what has to be true, row by row
- [Deploying](docs/deploy.md): hub install, clients and hardware checks

Public domain (CC0). Gate: `tools/gate.sh`.
