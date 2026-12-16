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


OCTETS = ["2C", "41", "5A", "12", "9F", "0B"]


def test_rejects_address_in_file_name_without_repeating_it():
    for sep in ("_", ""):
        name = sep.join(OCTETS)
        found = problems(f"{name}.txt", b"")
        assert found
        assert name not in " ".join(found)


def test_rejects_other_spellings():
    bare = "".join(OCTETS)
    mixed = "{}:{}-{}:{}-{}:{}".format(*OCTETS)
    spaced = " ".join(OCTETS)
    for text in (bare, bare.lower(), mixed, spaced, "port 22 " + ":".join(OCTETS), "bose-" + bare):
        assert problems("a.md", f"speaker {text} here".encode()), text


def test_rejects_spaced_link_key():
    assert problems("a.txt", b"Link key: " + b"0f " * 16)


def test_accepts_timestamps_uuids_hashes_and_hex_dumps():
    ordinary = (
        b"2026-12-16 03:34:29 at 202612160334\n"
        b"uuid 0000110b-0000-1000-8000-00805f9b34fb\n"
        b"commit 84e030a and 575f5a5c0ffee0123456789abcdef0123456789a\n"
        b"04 05 04 00 40 00 08\n"
    )
    assert not problems("a.py", ordinary)
