# goluboytooth

*"Goluboy" is Russian for light blue.*

Bluetooth that nobody has to think about. The speaker and keyboard belong to the home, not to
whichever computer happened to pair with them last. One always-on box holds the pairings; other
computers reach the devices over the network. Every connection is disposable: anything may be
killed, reset or switched off, and the system comes back without a human.

**State:** just started. A Bose SoundLink Revolve is paired with a Linux box and its link is being
recorded. The first code
lists the drops in a recording: `zig build btsnoop -- FILE...`. The connect
loop is `zig-out/bin/goluboytooth DEVICES.json` after `zig build`; the file is
`{"speaker": {"address": "..."}}`, and `"wanted": false` leaves the speaker alone. No service starts it
yet, and it has not connected a real speaker yet. `packaging/goluboytooth.service` is the user unit that
restarts it on any exit; nothing installs it yet.

- [Design](docs/design.md): what we are building and why
- [Acceptance](docs/acceptance.md): what has to be true, row by row

Public domain (CC0). Gate: `tools/gate.sh`.
