#!/usr/bin/env python3
"""Independent verifier for shared BLE golden vectors.

This script deliberately re-implements the wire parsing instead of importing the
generator, so a layout mistake in the generator is caught rather than repeated.
Run from repository root: python3 shared/tests/verify_vectors.py
"""
from __future__ import annotations

import hashlib
import json
import struct
import sys
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def u32(b: bytes, o: int) -> int:
    return struct.unpack_from("<I", b, o)[0]


def u64(b: bytes, o: int) -> int:
    return struct.unpack_from("<Q", b, o)[0]


def payload_after_hex(seq: list[dict], prefix: str) -> bytes:
    return b"".join(bytes.fromhex(f["hex"]) for f in seq if f["kind"] != prefix)


def check_transfer(path: Path) -> tuple[int, int]:
    doc = json.loads(path.read_text())
    mtu = doc["mtu"]
    content_max = mtu - 16
    assert doc["data_content_max"] == content_max
    seq = doc["sequence"]
    assert seq and seq[0]["kind"] == "STATUS"
    status = bytes.fromhex(seq[0]["hex"])
    assert len(status) == 7 and status[0] == 0x13
    pending = u32(status, 3)
    assert status[2] == 87 and pending == 7

    current_id = None
    expected_off = 0
    content_len = 0
    expected_crc = 0
    chunks = bytearray()
    transfers = 0
    acks = 0
    for frame in seq[1:]:
        raw = bytes.fromhex(frame["hex"])
        kind = frame["kind"]
        if kind == "BEGIN":
            assert current_id is None, "nested BEGIN"
            assert len(raw) == 46 and raw[0] == 0x10
            current_id = u64(raw, 1)
            assert current_id != 0
            expected_off = 0
            content_len = u32(raw, 38)
            expected_crc = u32(raw, 42)
            chunks = bytearray()
        elif kind == "DATA":
            assert current_id is not None and raw[0] == 0x11
            assert u64(raw, 1) == current_id
            assert len(raw) > 13 and len(raw) <= mtu - 3
            assert len(raw) - 13 <= content_max
            off = u32(raw, 9)
            assert off == expected_off, (off, expected_off)
            assert off == frame["byte_offset"]
            chunks.extend(raw[13:])
            expected_off += len(raw) - 13
        elif kind == "END":
            assert current_id is not None and len(raw) == 9 and raw[0] == 0x12
            assert u64(raw, 1) == current_id
            assert len(chunks) == content_len
            assert expected_off == content_len
            assert (zlib.crc32(chunks) & 0xFFFFFFFF) == expected_crc
            transfers += 1
            current_id = None
        elif kind == "PHONE_ACK_AFTER_PERSIST":
            assert current_id is None and len(raw) == 9 and raw[0] == 0x02
            acks += 1
        else:
            raise AssertionError(f"unexpected frame kind {kind}")
    assert current_id is None
    assert transfers == 7 and acks == 7, (transfers, acks)
    return transfers, len(seq)


def check_doc() -> None:
    doc = json.loads((ROOT / "vectors.json").read_text())
    assert doc["protocol_version"] == 1
    assert doc["control_frames"]["hello"]["hex"] == "0001"
    assert len(bytes.fromhex(doc["control_frames"]["hello"]["hex"])) == 2
    assert len(bytes.fromhex(doc["control_frames"]["time_sync"]["hex"])) == 9
    assert len(bytes.fromhex(doc["control_frames"]["ack_101"]["hex"])) == 9
    assert len(bytes.fromhex(doc["control_frames"]["retransmit_102"]["hex"])) == 9
    assert len(bytes.fromhex(doc["status"]["hex"])) == 7
    assert doc["mtu"]["minimum"] == 64
    assert doc["mtu"]["data_content_max_64"] == 48
    assert doc["mtu"]["data_content_max_247"] == 231
    for item in doc["items"]:
        begin = bytes.fromhex(item["begin_hex"])
        assert len(begin) == 46 and begin[0] == 0x10
        assert u64(begin, 1) == item["item_id"]
        assert u64(begin, 9) == item["session_id"]
        assert begin[17] == item["type"]
        assert u64(begin, 18) == item["start_utc_ms"]
        assert u64(begin, 26) == item["sample_offset"]
        assert u32(begin, 34) == item["sample_count"]
        assert u32(begin, 38) == item["content_length"]
        assert u32(begin, 42) == item["content_crc32"]
        if item["content_path"]:
            content = (ROOT / item["content_path"]).read_bytes()
            assert len(content) == item["content_length"]
            assert hashlib.sha256(content).hexdigest() == item["sha256"]
            assert (zlib.crc32(content) & 0xFFFFFFFF) == item["content_crc32"]
        else:
            assert item["content_length"] == 0 and item["content_crc32"] == 0
        assert bytes.fromhex(item["end_hex"]) == struct.pack("<BQ", 0x12, item["item_id"])
    assert doc["session"]["total_samples"] == 7 * 0 + sum(
        i["sample_count"] for i in doc["items"] if i["type"] in (1, 5)
    )
    print("vectors.json: OK")


def check_negatives() -> None:
    doc = json.loads((ROOT / "negatives.json").read_text())
    assert doc["crc_mismatch"]["expected"].startswith("validate_failure")
    bad = bytes.fromhex(doc["crc_mismatch"]["sequence"][0]["hex"])
    assert len(bad) == 46
    # Data is untouched; CRC intentionally differs from actual payload CRC.
    good = json.loads((ROOT / "vectors.json").read_text())["items"][1]
    assert u32(bad, 42) == (good["content_crc32"] ^ 1)
    truncated = doc["truncated_data"]["sequence"]
    assert not any(f["kind"] == "END" for f in truncated)
    offset = doc["offset_gap"]["sequence"]
    data_offsets = [u32(bytes.fromhex(f["hex"]), 9) for f in offset if f["kind"] == "DATA"]
    assert len(data_offsets) >= 2
    assert data_offsets[1] != 48, "offset gap vector unexpectedly contiguous"
    event = bytes.fromhex(doc["empty_event_nonzero_crc"]["sequence"][0]["hex"])
    assert u32(event, 38) == 0 and u32(event, 42) == 1
    print("negatives.json: OK")


def main() -> None:
    check_doc()
    check_negatives()
    for mtu in (64, 247):
        transfers, frames = check_transfer(ROOT / f"transfer-mtu{mtu}.json")
        print(f"transfer-mtu{mtu}.json: OK ({transfers} items, {frames} records)")
    print("All shared BLE vectors verified.")


if __name__ == "__main__":
    try:
        main()
    except AssertionError as exc:
        print(f"VECTOR VERIFICATION FAILED: {exc}", file=sys.stderr)
        raise
