#!/bin/sh
# pre-commit hook: the leak check always runs on what is staged; the full gate runs when code changes.
root=$(git rev-parse --show-toplevel) || exit 0
"$root/tools/leakcheck.sh" --staged || exit 1
git diff --cached --name-only | grep -Eq '\.(zig|zon|py|sh|toml|yml|json)$' || exit 0
exec "$root/tools/gate.sh"
