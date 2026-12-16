#!/usr/bin/env python3
"""Refuse device addresses, radio captures and bonding keys in this public repository."""
import argparse
import re
import subprocess
import sys
from pathlib import Path

HEX = r"[0-9A-Fa-f]"
_PAIR = rf"{HEX}{{2}}"
# Six pairs joined by any mix of punctuation, not cut out of a longer run.
PUNCTUATED = re.compile(rf"(?<!{HEX})(?<!{_PAIR}[:_-]){_PAIR}(?:[:_-]{_PAIR}){{5}}(?!{HEX})(?![:_-]{_PAIR})".encode())
# A whole run of pairs that may include spaces; an address only if it is exactly six long (longer is a hex dump).
RUN = re.compile(rf"(?<![0-9A-Za-z]){_PAIR}(?:[ :_-]{_PAIR}(?![0-9A-Za-z]))+".encode())
BARE = re.compile(rb"(?<![0-9A-Za-z])[0-9A-Fa-f]{12}(?![0-9A-Za-z])")
UUID = re.compile(rf"{HEX}{{8}}-(?:{HEX}{{4}}-){{3}}{HEX}{{12}}".encode())
PLACEHOLDERS = {b"00:00:00:00:00:00", b"AA:BB:CC:DD:EE:FF", b"11:22:33:44:55:66"}
KEY = re.compile(rb"(?i)(link ?key|LinkKey|LongTermKey)\W{0,4}(?:[0-9a-f]{2}[ :_-]?){15}[0-9a-f]{2}")


def has_address(data: bytes) -> bool:
    data = UUID.sub(b".", data)
    candidates = [m.group(0) for m in PUNCTUATED.finditer(data)]
    candidates += [m.group(0) for m in RUN.finditer(data) if len(re.findall(rb"[0-9A-Fa-f]{2}", m.group(0))) == 6]
    # Without separators, require a digit and a letter: twelve digits alone are usually a timestamp.
    candidates += [t for t in BARE.findall(data) if not t.isdigit() and not t.isalpha()]
    known = {re.sub(rb"[^0-9A-F]", b"", p) for p in PLACEHOLDERS}
    return any(re.sub(rb"[^0-9A-F]", b"", c.upper()) not in known for c in candidates)


def problems(name: str, data: bytes) -> list[str]:
    found = []
    raw_name = name.encode("utf-8", "surrogateescape")
    if has_address(raw_name):
        name = "<file name withheld>"  # the report itself must not repeat the address
        found.append(f"{name}: device address in file name")
    if raw_name.endswith((b".btsnoop", b".pcap", b".pcapng")) or data.startswith(b"btsnoop\0"):
        found.append(f"{name}: radio capture")
    if has_address(data):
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
