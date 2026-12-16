#!/bin/sh
# Quality gate, run before commits and by CI. Exit 0 GREEN, 2 RED, 3 UNKNOWN (a tool is missing).
set -u
cd "$(dirname "$0")/.." || exit 3
ruff=${GBT_RUFF:-$(command -v ruff || echo "$HOME/.cache/bssh-tools/ruff")}
[ -x "$ruff" ] || { echo "UNKNOWN: ruff not found (set GBT_RUFF)"; exit 3; }
python3 -m pytest --version >/dev/null 2>&1 || { echo "UNKNOWN: python3 -m pytest missing"; exit 3; }
red=0
step() { name=$1; shift; if "$@"; then echo "ok   $name"; else echo "FAIL $name"; red=2; fi; }
step ruff "$ruff" check goluboytooth tools tests
step leakcheck python3 tools/leakcheck.py --tracked
step test python3 -m pytest -q -p no:cacheprovider tests
[ "$red" = 0 ] && echo "GATE GREEN" || echo "GATE RED"
exit $red
