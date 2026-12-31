#!/bin/sh
# Install the Mac recorder and the gbt launcher with the Mac's own clang.
# Usage, from the repository checkout on the Mac: packaging/install-mac.sh
#
# Installs `mac-recorder` (built from packaging/mac-recorder.c) and `gbt` next to it in
# ~/.local/bin (GBT_BIN_DIR overrides the directory, GBT_CLANG overrides clang).
set -eu
repo=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
bindir=${GBT_BIN_DIR:-$HOME/.local/bin}
clang=${GBT_CLANG:-clang}
command -v "$clang" >/dev/null 2>&1 || {
    echo "install-mac: clang not found (set GBT_CLANG)" >&2
    exit 1
}
mkdir -p "$bindir"
tmp="$bindir/.mac-recorder.$$"
trap 'rm -f "$tmp"' EXIT HUP INT TERM
"$clang" -O2 -Wall -Wextra -o "$tmp" "$repo/packaging/mac-recorder.c" \
    -framework AudioToolbox -framework CoreFoundation
chmod 755 "$tmp"
mv -f "$tmp" "$bindir/mac-recorder"
trap - EXIT HUP INT TERM
install -m 755 "$repo/packaging/gbt" "$bindir/gbt"
echo "installed $bindir/gbt and $bindir/mac-recorder"
case ":${PATH:-}:" in
    *":$bindir:"*) ;;
    *) echo "add $bindir to PATH to run gbt by name" >&2 ;;
esac
