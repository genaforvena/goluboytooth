"""List connects and disconnects in a btsnoop capture: python3 -m goluboytooth.btsnoop FILE...

Exit 0: the whole file was read. Exit 3: UNKNOWN (truncated, unknown format, lost or no packets),
so an empty list must not be read as "no drops". Device addresses and keys are never printed.
"""
import datetime
import struct
import sys
from dataclasses import dataclass
from pathlib import Path

MAGIC = b"btsnoop\0"
H4, MONITOR = 1002, 2001
EPOCH_US = 0x00DCDDB30F2F8000  # btsnoop timestamp of 1970-01-01
MONITOR_EVENT, MONITOR_CLOSE = 3, 9
REASONS = {
    0x04: "page timeout",
    0x05: "authentication failure",
    0x08: "connection timeout (link lost)",
    0x0B: "connection already exists",
    0x10: "connection accept timeout",
    0x13: "remote user terminated",
    0x14: "remote low resources",
    0x15: "remote powering off",
    0x16: "terminated by local host",
    0x22: "LL response timeout",
    0x3E: "failed to be established",
}


@dataclass(frozen=True)
class LinkEvent:
    time_us: int  # Unix microseconds, UTC
    kind: str  # connect, connect-failed, disconnect, controller-closed
    handle: int
    reason: int | None = None  # HCI error code; None where the controller gave none
    adapter: int = 0

    def line(self) -> str:
        when = datetime.datetime.fromtimestamp(self.time_us / 1e6, datetime.UTC)
        text = f"{when:%Y-%m-%dT%H:%M:%S}.{when.microsecond // 1000:03d}Z {self.kind} handle={self.handle}"
        if self.reason is not None:
            text += f" reason=0x{self.reason:02x} ({REASONS.get(self.reason, 'unnamed code')})"
        return text


def _event(body: bytes) -> tuple[str, int, int | None] | None:
    """(kind, handle, reason) for a connection event; ValueError if it is cut short."""
    if len(body) < 2 or len(body) < 2 + body[1]:
        raise ValueError("short HCI event")
    code, params = body[0], body[2 : 2 + body[1]]
    if code == 0x3E and params[:1] in (b"\x01", b"\x0a"):  # LE (enhanced) connection complete
        code, params = 0x03, params[1:]
    if code not in (0x03, 0x05, 0x2C):
        return None
    if len(params) < (4 if code == 0x05 else 3):
        raise ValueError("short connection event")
    status, handle = params[0], int.from_bytes(params[1:3], "little") & 0x0FFF
    if code == 0x05:
        return ("disconnect", handle, params[3]) if status == 0 else None
    return ("connect", handle, None) if status == 0 else ("connect-failed", handle, status)


def decode(data: bytes) -> tuple[list[LinkEvent], list[str]]:
    """Events found, and what makes the list incomplete (empty when nothing does)."""
    if len(data) < 16 or not data.startswith(MAGIC):
        return [], ["not a btsnoop file"]
    version, datalink = struct.unpack_from(">II", data, 8)
    if version != 1 or datalink not in (H4, MONITOR):
        return [], [f"unknown btsnoop version {version} or datalink {datalink}"]
    events: list[LinkEvent] = []
    problems: set[str] = set()
    open_links: set[tuple[int, int]] = set()
    offset, packets = 16, 0
    while offset < len(data):
        if offset + 24 > len(data):
            problems.add("truncated record header")
            break
        original, length, flags, drops, stamp = struct.unpack_from(">IIIIq", data, offset)
        offset += 24
        if offset + length > len(data):
            problems.add("truncated record")
            break
        packet = data[offset : offset + length]
        offset += length
        time_us = stamp - EPOCH_US
        if drops:
            problems.add("the recorder dropped packets")
        adapter, body = 0, None
        if datalink == MONITOR:
            adapter, opcode = flags >> 16, flags & 0xFFFF
            if opcode == MONITOR_EVENT:
                body = packet
            elif opcode == MONITOR_CLOSE:
                # Links die with the controller and no disconnect event is sent.
                for gone in sorted(link for link in open_links if link[0] == adapter):
                    events.append(LinkEvent(time_us, "controller-closed", gone[1], adapter=adapter))
                    open_links.discard(gone)
            packets += opcode in (2, 3, 4, 5, 6, 7)
        else:
            packets += 1
            if packet[:1] == b"\x04":
                body = packet[1:]
        if body is None:
            continue
        if original > length:
            problems.add("event cut short by the recorder")
        try:
            found = _event(body)
        except ValueError as exc:
            problems.add(str(exc))
            continue
        if found:
            kind, handle, reason = found
            events.append(LinkEvent(time_us, kind, handle, reason, adapter))
            if kind == "connect":
                open_links.add((adapter, handle))
            elif kind == "disconnect":
                open_links.discard((adapter, handle))
    if not packets:
        problems.add("no HCI packets")
    return events, sorted(problems)


def main(paths: list[str]) -> int:
    if not paths:
        print("usage: python3 -m goluboytooth.btsnoop FILE...")
        return 3
    status = 0
    for path in paths:
        try:
            events, problems = decode(Path(path).read_bytes())
        except OSError as exc:
            events, problems = [], [f"unreadable: {exc.strerror}"]
        name = Path(path).name
        for event in events:
            print(event.line())
        if problems:
            print(f"UNKNOWN {name}: {'; '.join(problems)}")
            status = 3
        else:
            print(f"read {name}: {len(events)} link events")
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
