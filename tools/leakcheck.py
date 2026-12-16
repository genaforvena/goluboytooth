#!/usr/bin/env python3
"""Refuse device addresses, radio captures and bonding keys in this public repository."""
import argparse
import re
import subprocess
import sys
from pathlib import Path

HEX = r"[0-9A-Fa-f]"
_EDGE = r"0-9A-Fa-f:-"
_OCTETS = rf"{HEX}{{2}}([:_-])(?:{HEX}{{2}}\1){{4}}{HEX}{{2}}"
ADDRESS = re.compile(rf"(?<![{_EDGE}]){_OCTETS}(?![{_EDGE}])".encode())
PLACEHOLDERS = {b"00:00:00:00:00:00", b"AA:BB:CC:DD:EE:FF", b"11:22:33:44:55:66"}
KEY = re.compile(rb"(?i)(link ?key|LinkKey|LongTermKey)\W{0,4}[0-9a-f]{32}")


def problems(name: str, data: bytes) -> list[str]:
    found = []
    if name.endswith((".btsnoop", ".pcap", ".pcapng")) or data.startswith(b"btsnoop\0"):
        found.append(f"{name}: radio capture")
    if any(m.group(0).upper() not in PLACEHOLDERS for m in ADDRESS.finditer(data)):
        found.append(f"{name}: device address")
    if KEY.search(data):
        found.append(f"{name}: bonding key")
    return found


def git(repo: Path, *args: str) -> bytes:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, check=True, timeout=60).stdout


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--staged", action="store_true")
    group.add_argument("--tracked", action="store_true")
    parser.add_argument("--repo", type=Path, default=Path("."))
    args = parser.parse_args()
    listing = ("diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR") if args.staged else ("ls-files", "-z")
    found = []
    try:
        for raw in git(args.repo, *listing).split(b"\0"):
            if raw:
                name = raw.decode("utf-8", "surrogateescape")
                found += problems(name, git(args.repo, "show", f":{name}"))
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"UNKNOWN: {exc}")
        return 3
    for line in found:
        print(line)
    return 2 if found else 0


if __name__ == "__main__":
    sys.exit(main())
