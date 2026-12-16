#!/bin/sh
# Quality gate, run before commits and by CI. Exit 0 GREEN, 2 RED, 3 UNKNOWN (a tool is missing).
set -u
cd "$(dirname "$0")/.." || exit 3
zig=${GBT_ZIG:-$(command -v zig || echo "$HOME/.local/bin/zig")}
[ -x "$zig" ] || { echo "UNKNOWN: zig not found (set GBT_ZIG)"; exit 3; }
red=0
step() { name=$1; shift; if "$@"; then echo "ok   $name"; else echo "FAIL $name"; red=2; fi; }
step fmt "$zig" fmt --check build.zig src
step test "$zig" build test
step leakcheck tools/leakcheck.sh --tracked
[ "$red" = 0 ] && echo "GATE GREEN" || echo "GATE RED"
exit $red
