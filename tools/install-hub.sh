#!/bin/sh
# Install the hub pieces (binaries, desired-state dir, user units, WirePlumber drop-in).
# Does not start or restart anything.
# --enable also enables both units at user login/boot (still does not start them now).
set -eu
repo=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
bindir="$HOME/.local/bin"
confdir="${XDG_CONFIG_HOME:-$HOME/.config}/goluboytooth"
unitdir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
wpdir="${XDG_CONFIG_HOME:-$HOME/.config}/wireplumber/bluetooth.lua.d"
zig=${GBT_ZIG:-$(command -v zig || echo "$HOME/.local/bin/zig")}
enable=0
for arg in "$@"; do
  case "$arg" in
    --enable) enable=1 ;;
    *) echo "usage: tools/install-hub.sh [--enable]" >&2; exit 2 ;;
  esac
done
[ -x "$zig" ] || { echo "UNKNOWN: zig not found (set GBT_ZIG)" >&2; exit 3; }
(cd "$repo" && "$zig" build -Doptimize=ReleaseSafe)
mkdir -p "$bindir" "$confdir" "$unitdir" "$wpdir"
install -m 755 "$repo/zig-out/bin/goluboytooth" "$bindir/goluboytooth"
install -m 755 "$repo/zig-out/bin/netaudio" "$bindir/netaudio"
install -m 755 "$repo/zig-out/bin/gbt" "$bindir/gbt"
install -m 755 "$repo/packaging/gbt-audio.sh" "$bindir/gbt-audio"
if [ -n "${GBT_DEVICES:-}" ]; then
  install -m 600 "$GBT_DEVICES" "$confdir/devices.json"
fi
if [ ! -f "$confdir/devices.json" ]; then
  echo "missing $confdir/devices.json; run with GBT_DEVICES=/path/to/devices.json" >&2
  exit 2
fi
install -m 644 "$repo/packaging/goluboytooth.service" "$unitdir/goluboytooth.service"
install -m 644 "$repo/packaging/goluboytooth-audio.service" "$unitdir/goluboytooth-audio.service"
install -m 644 "$repo/packaging/51-goluboytooth-no-logind.lua" "$wpdir/51-goluboytooth-no-logind.lua"
systemctl --user daemon-reload
if [ "$enable" = 1 ]; then
  systemctl --user enable goluboytooth.service goluboytooth-audio.service
  echo "installed and enabled (not started). Start them: systemctl --user start goluboytooth.service goluboytooth-audio.service"
else
  echo "installed (not enabled). Enable and start: systemctl --user enable --now goluboytooth.service goluboytooth-audio.service"
fi
