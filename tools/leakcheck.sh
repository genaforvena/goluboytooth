#!/bin/sh
# Build the leak check and run it: tools/leakcheck.sh --staged|--tracked [--repo PATH].
# `zig build` turns every non-zero exit into 1, so the built binary is run directly.
# Exit 0 nothing found, 2 found something, 3 UNKNOWN.
root=$(dirname "$0")/..
zig=${GBT_ZIG:-$(command -v zig || echo "$HOME/.local/bin/zig")}
(cd "$root" && "$zig" build) || { echo "UNKNOWN: zig build failed"; exit 3; }
exec "$root/zig-out/bin/leakcheck" "$@"
