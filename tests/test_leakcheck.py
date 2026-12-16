import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parents[1] / "tools"))
from leakcheck import problems  # noqa: E402


def address():
    return ":".join(["12", "34", "56", "78", "9A", "BC"]).encode()


def test_rejects_address_capture_and_key():
    assert problems("a.md", b"speaker " + address())
    assert problems("a.py", b"dev_" + address().replace(b":", b"_"))
    assert problems("x.btsnoop", b"")
    assert problems("x.bin", b"btsnoop\x00\x00")
    assert problems("a.txt", b"Link key: " + b"0f" * 16)


def test_accepts_ordinary_code_and_placeholders():
    assert not problems("a.py", b"print('AA:BB:CC:DD:EE:FF', '12:34:56')\n")
