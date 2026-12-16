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
# Python being ported to Zig (acceptance rows 0.2 and 1.1); delete this block with the last of it.
if [ -f tools/leakcheck.py ]; then
	python3 -m pytest --version >/dev/null 2>&1 || { echo "UNKNOWN: python3 -m pytest missing"; exit 3; }
	step leakcheck python3 tools/leakcheck.py --tracked
	step python-tests python3 -m pytest -q -p no:cacheprovider tests
fi
[ "$red" = 0 ] && echo "GATE GREEN" || echo "GATE RED"
exit $red
