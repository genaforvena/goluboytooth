import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parents[1]))
from goluboytooth.btsnoop import EPOCH_US, decode, main  # noqa: E402


def record(flags, packet, second=0, drops=0):
    return struct.pack(">IIIIq", len(packet), len(packet), flags, drops, EPOCH_US + second * 1_000_000) + packet


def capture(*records, datalink=2001):
    return b"btsnoop\0" + struct.pack(">II", 1, datalink) + b"".join(records)


def event(code, params):
    return bytes([code, len(params)]) + params


CONNECT = event(0x03, bytes([0, 0x0B, 0]) + bytes(6) + bytes([1, 0]))
DISCONNECT = event(0x05, bytes([0, 0x0B, 0, 0x08]))
FAILED = event(0x03, bytes([0x04, 0, 0]) + bytes(6) + bytes([1, 0]))


def summary(events):
    return [(e.time_us // 1_000_000, e.kind, e.handle, e.reason) for e in events]


def test_lists_connects_disconnects_and_failures():
    events, problems = decode(capture(record(3, CONNECT, 1), record(3, DISCONNECT, 2), record(3, FAILED, 3)))
    assert not problems
    assert summary(events) == [(1, "connect", 11, None), (2, "disconnect", 11, 8), (3, "connect-failed", 0, 4)]
    assert "1970-01-01T00:00:02.000Z disconnect handle=11 reason=0x08 (connection timeout" in events[1].line()


def test_h4_and_le():
    le = event(0x3E, bytes([0x01, 0, 0x40, 0]) + bytes(15))
    events, problems = decode(capture(record(3, b"\x04" + le), datalink=1002))
    assert not problems
    assert summary(events) == [(0, "connect", 64, None)]


def test_controller_closing_ends_open_links():
    events, _ = decode(capture(record(3, CONNECT, 1), record(9, b"", 5)))
    assert summary(events)[-1] == (5, "controller-closed", 11, None)


def test_truncated_unknown_empty_and_lossy_are_never_clean():
    whole = capture(record(3, CONNECT), record(3, DISCONNECT))
    events, problems = decode(whole[:-3])
    assert summary(events) == [(0, "connect", 11, None)] and problems == ["truncated record"]
    assert decode(whole + b"\0" * 5)[1] == ["truncated record header"]
    for bad in (b"", b"hello", capture(datalink=2001), capture(record(3, CONNECT), datalink=9999),
                capture(record(3, CONNECT, drops=2)), capture(record(3, CONNECT[:5]))):
        assert decode(bad)[1], bad


def test_exit_status(tmp_path, capsys):
    good = tmp_path / "good"
    good.write_bytes(capture(record(3, CONNECT)))
    assert main([str(good)]) == 0
    assert main([str(good), str(tmp_path / "missing")]) == 3
    assert "UNKNOWN missing" in capsys.readouterr().out
