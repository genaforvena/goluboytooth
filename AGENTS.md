# goluboytooth

Build what [docs/design.md](docs/design.md) describes until every row of
[docs/acceptance.md](docs/acceptance.md) is `verified` or `owner`. Read both first. One shared
checkout, branch `main`, scoped commits. `tools/gate.sh` must be green.

## Zig

All product code and repo tools are Zig 0.17.1 (`zig build test`, `zig fmt`), standard library only.
Do not add Python. This Zig is newer than what you remember: before using a standard-library or build
API, read it under `~/.local/zig-0.17.1/lib/`. Do not install or upgrade Zig.

## Roles

- **builder** writes the code, one row per commit, each with a test that needs no radio.
- **breaker** tries to break each landed row and alone marks it `verified`.
- **docs** keeps README and docs true, short and readable by someone new.
- **novice** does real tasks using only the docs and reports what failed.

## This is a real home

- The radio and the speaker are real and shared. The only device you may touch is the one named in
  the site file `operator/devices.json`. Never pair, connect to, probe or remove anything else.
- Never remove that bond or run `bluetoothctl remove`: only a person can pair it again.
- Make no audible sound. A stream of pure silence is fine. Never change the default audio output.
- `bluetoothctl power off` / `power on` is allowed for a test; always power it back on.
- No sudo, no installs. A row that needs them is `owner`.
- Captures contain the bonding key. They stay in the site home, are never committed, pasted into a
  wall or chat, or quoted beyond event type, time and reason code. No device addresses in git.

## Plant plumbing is not yours

Units, timers, the pinned release, slices and the host guard belong to the guidance session. If one
is RED, write one line in your wall, send `operator` one DM, and carry on with your rows.
