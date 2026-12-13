#!/usr/bin/env python3
"""Generate the shared BLE golden vectors used by firmware and Android tests.

All integers are little-endian. CRC is IEEE/zlib CRC32 over full content.
Run from repository root: python3 shared/tests/generate_vectors.py
"""
from __future__ import annotations

import hashlib
import json
import struct
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent
AUDIO = ROOT / "audio"

PROTOCOL_VERSION = 1
SERVICE_UUID = "a6d04120-f803-4aa1-a85a-1a674f6885c0"
CONTROL_UUID = "a6d04121-f803-4aa1-a85a-1a674f6885c0"
DATA_UUID = "a6d04122-f803-4aa1-a85a-1a674f6885c0"
DEVICE = "CC:3A:61:00:00:01"
SESSION_ID = 0x1122334455667788
START_UTC_MS = 1_795_510_800_000  # 2026-11-24T09:00:00Z

TYPE_AUDIO = 1
TYPE_MARKER = 2
TYPE_START = 3
TYPE_STOP = 4
TYPE_GAP = 5


def crc32(content: bytes) -> int:
    return zlib.crc32(content) & 0xFFFFFFFF


def hello(version: int = PROTOCOL_VERSION) -> bytes:
    return struct.pack("<BB", 0x00, version)


def time_sync(utc_ms: int) -> bytes:
    return struct.pack("<BQ", 0x01, utc_ms)


def ack(item_id: int) -> bytes:
    return struct.pack("<BQ", 0x02, item_id)


def retransmit(item_id: int) -> bytes:
    return struct.pack("<BQ", 0x03, item_id)


def begin(item_id: int, session_id: int, type_: int, start_utc_ms: int,
          sample_offset: int, sample_count: int, content: bytes) -> bytes:
    return struct.pack(
        "<BQQBQQIII",
        0x10,
        item_id,
        session_id,
        type_,
        start_utc_ms,
        sample_offset,
        sample_count,
        len(content),
        crc32(content),
    )


def data(item_id: int, byte_offset: int, content: bytes) -> bytes:
    assert content
    return struct.pack("<BQI", 0x11, item_id, byte_offset) + content


def end(item_id: int) -> bytes:
    return struct.pack("<BQ", 0x12, item_id)


def status(recording: bool, cache_critical: bool, battery: int, pending: int) -> bytes:
    state = (1 if recording else 0) | (2 if cache_critical else 0)
    return struct.pack("<BBBI", 0x13, state, battery, pending)


def hx(b: bytes) -> str:
    return b.hex()


def audio_meta(path: Path) -> dict:
    b = path.read_bytes()
    return {
        "path": f"audio/{path.name}",
        "content_length": len(b),
        "content_crc32": crc32(b),
        "content_crc32_hex": f"{crc32(b):08x}",
        "sha256": hashlib.sha256(b).hexdigest(),
    }


def frames_for_item(item: dict, mtu: int) -> list[dict]:
    content = b"" if item.get("content_path") is None else (ROOT / item["content_path"]).read_bytes()
    b = begin(item["item_id"], item["session_id"], item["type"], item["start_utc_ms"],
              item["sample_offset"], item["sample_count"], content)
    frames = [{"kind": "BEGIN", "hex": hx(b)}]
    chunk_size = mtu - 16  # MTU - ATT notify header(3) - DATA header(13)
    assert chunk_size > 0
    for off in range(0, len(content), chunk_size):
        chunk = content[off:off + chunk_size]
        frames.append({
            "kind": "DATA",
            "byte_offset": off,
            "content_length": len(chunk),
            "hex": hx(data(item["item_id"], off, chunk)),
        })
    frames.append({"kind": "END", "hex": hx(end(item["item_id"]))})
    return frames


def main() -> None:
    seg0 = audio_meta(AUDIO / "seg-0.ogg")
    seg1 = audio_meta(AUDIO / "seg-1.ogg")
    seg2 = audio_meta(AUDIO / "seg-2.ogg")
    items = [
        {
            "item_id": 100, "session_id": SESSION_ID, "type": TYPE_START,
            "type_name": "SESSION_START", "start_utc_ms": START_UTC_MS,
            "sample_offset": 0, "sample_count": 0, "content_path": None,
        },
        {
            "item_id": 101, "session_id": SESSION_ID, "type": TYPE_AUDIO,
            "type_name": "AUDIO", "start_utc_ms": START_UTC_MS,
            "sample_offset": 0, "sample_count": 64000, "content_path": seg0["path"],
        },
        {
            "item_id": 102, "session_id": SESSION_ID, "type": TYPE_AUDIO,
            "type_name": "AUDIO", "start_utc_ms": START_UTC_MS + 4000,
            "sample_offset": 64000, "sample_count": 64000, "content_path": seg1["path"],
        },
        {
            "item_id": 103, "session_id": SESSION_ID, "type": TYPE_AUDIO,
            "type_name": "AUDIO", "start_utc_ms": START_UTC_MS + 8000,
            "sample_offset": 128000, "sample_count": 48644, "content_path": seg2["path"],
        },
        {
            "item_id": 104, "session_id": SESSION_ID, "type": TYPE_MARKER,
            "type_name": "MARKER", "start_utc_ms": START_UTC_MS + 6000,
            "sample_offset": 96000, "sample_count": 0, "content_path": None,
        },
        {
            "item_id": 105, "session_id": SESSION_ID, "type": TYPE_GAP,
            "type_name": "KNOWN_GAP", "start_utc_ms": START_UTC_MS + 11040,
            "sample_offset": 176644, "sample_count": 8000, "content_path": None,
        },
        {
            "item_id": 106, "session_id": SESSION_ID, "type": TYPE_STOP,
            "type_name": "SESSION_STOP", "start_utc_ms": START_UTC_MS + 11540,
            "sample_offset": 184644, "sample_count": 0, "content_path": None,
        },
    ]
    for item in items:
        if item["content_path"]:
            meta = audio_meta(ROOT / item["content_path"])
            assert meta["content_length"] == item.get("content_length", meta["content_length"])
            item.update(meta)
        else:
            item.update({
                "content_length": 0,
                "content_crc32": 0,
                "content_crc32_hex": "00000000",
                "sha256": hashlib.sha256(b"").hexdigest(),
            })

    # A duplicate resend of item 101 and a CRC-corrupted resend are useful for
    # receiver tests. Both are generated from the same immutable audio sample.
    golden = {
        "protocol_version": PROTOCOL_VERSION,
        "uuids": {
            "service": SERVICE_UUID,
            "control": CONTROL_UUID,
            "data": DATA_UUID,
        },
        "device": DEVICE,
        "mtu": {
            "requested": 517,
            "minimum": 64,
            "data_notification_payload_64": 61,
            "data_content_max_64": 48,
            "data_content_max_247": 231,
        },
        "control_frames": {
            "hello": {"hex": hx(hello()), "parsed": {"opcode": 0, "protocol_version": 1}},
            "time_sync": {
                "hex": hx(time_sync(START_UTC_MS)),
                "parsed": {"opcode": 1, "utc_ms": START_UTC_MS},
            },
            "ack_101": {"hex": hx(ack(101)), "parsed": {"opcode": 2, "item_id": 101}},
            "retransmit_102": {"hex": hx(retransmit(102)), "parsed": {"opcode": 3, "item_id": 102}},
        },
        "status": {
            "hex": hx(status(True, False, 87, 7)),
            "parsed": {"opcode": 19, "state": 1, "recording": True,
                       "cache_critical": False, "battery": 87, "pending": 7},
        },
        "session": {
            "session_id": SESSION_ID,
            "session_start_utc_ms": START_UTC_MS,
            "total_samples": 184644,
            "known_gap_samples": 8000,
            "audio_input": "audio/session.wav",
            "audio_input_sha256": hashlib.sha256((AUDIO / "session.wav").read_bytes()).hexdigest(),
            "synthetic_transcript_source": [
                "今天下午三点开会，记得带电脑，会议地点在二楼会议室。",
                "明天上午十点出发，别忘了带充电器。",
            ],
        },
        "items": [],
    }

    for item in items:
        item["begin_hex"] = hx(begin(
            item["item_id"], item["session_id"], item["type"], item["start_utc_ms"],
            item["sample_offset"], item["sample_count"],
            b"" if not item["content_path"] else (ROOT / item["content_path"]).read_bytes(),
        ))
        item["end_hex"] = hx(end(item["item_id"]))
        item["ack_hex"] = hx(ack(item["item_id"]))
        golden["items"].append(item)

    (ROOT / "vectors.json").write_text(
        json.dumps(golden, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )

    for mtu in (64, 247):
        sequence = [{
            "kind": "STATUS",
            "hex": hx(status(True, False, 87, 7)),
        }]
        for item in items:
            sequence.extend(frames_for_item(item, mtu))
            sequence.append({"kind": "PHONE_ACK_AFTER_PERSIST", "hex": hx(ack(item["item_id"]))})
        transfer = {
            "mtu": mtu,
            "data_notification_max_payload": mtu - 3,
            "data_content_max": mtu - 16,
            "note": "STATUS then one item at a time; phone ACK only after validate+fsync+DB commit.",
            "sequence": sequence,
        }
        (ROOT / f"transfer-mtu{mtu}.json").write_text(
            json.dumps(transfer, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )

    # Negative vectors. They intentionally violate the protocol and must be
    # rejected; no ACK may be sent for them.
    valid_seg0 = (AUDIO / "seg-0.ogg").read_bytes()
    bad_begin = bytearray(begin(101, SESSION_ID, TYPE_AUDIO, START_UTC_MS,
                                0, 64000, valid_seg0))
    bad_begin[42:46] = struct.pack("<I", crc32(valid_seg0) ^ 1)
    good_frames = frames_for_item(items[1], 64)
    offset_gap = [good_frames[0], good_frames[1]]
    if len(good_frames) > 3:
        offset_gap.append(good_frames[3])
    offset_gap.append(good_frames[-1])

    different = (AUDIO / "seg-1.ogg").read_bytes()
    conflict_begin = begin(101, SESSION_ID, TYPE_AUDIO, START_UTC_MS,
                           0, 64000, different)
    conflict_frames = [{"kind": "BEGIN", "hex": hx(conflict_begin)}]
    for off in range(0, len(different), 48):
        conflict_frames.append({"kind": "DATA", "byte_offset": off,
                                "content_length": len(different[off:off + 48]),
                                "hex": hx(data(101, off, different[off:off + 48]))})
    conflict_frames.append({"kind": "END", "hex": hx(end(101))})

    negatives = {
        "crc_mismatch": {
            "item_id": 101,
            "description": "Correct DATA bytes but BEGIN.content_crc32 XOR 1.",
            "sequence": [{"kind": "BEGIN", "hex": hx(bytes(bad_begin))}]
                        + [f for f in good_frames if f["kind"] != "BEGIN"],
            "expected": "validate_failure_no_ack_retransmit_at_most_twice",
        },
        "truncated_data": {
            "item_id": 101,
            "description": "Final DATA and END are missing; link drops.",
            "sequence": good_frames[:-2],
            "expected": "discard_partial_no_ack_no_transcription",
        },
        "offset_gap": {
            "item_id": 101,
            "description": "A middle DATA frame is omitted but END is present.",
            "sequence": offset_gap,
            "expected": "validate_failure_no_ack",
        },
        "item_id_conflict": {
            "item_id": 101,
            "description": "After item 101 is already persisted, a different payload reuses id 101.",
            "sequence": conflict_frames,
            "expected": "no_overwrite_no_ack_surface_conflict",
        },
        "empty_event_nonzero_crc": {
            "item_id": 104,
            "description": "A MARKER has content_length=0 but content_crc32=1.",
            "sequence": [{
                "kind": "BEGIN",
                "hex": hx(begin(104, SESSION_ID, TYPE_MARKER, START_UTC_MS + 6000,
                                96000, 0, b"")[:-4] + struct.pack("<I", 1)),
            }, {"kind": "END", "hex": hx(end(104))}],
            "expected": "validate_failure_no_ack",
        },
    }
    (ROOT / "negatives.json").write_text(
        json.dumps(negatives, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )

    print("Wrote vectors.json, transfer-mtu64.json, transfer-mtu247.json, negatives.json")
    print("audio sha256:")
    for p in sorted(AUDIO.iterdir()):
        print(p.name, hashlib.sha256(p.read_bytes()).hexdigest())
    print("BEGIN/DATA chunk counts:")
    for mtu in (64, 247):
        print(mtu, len(json.loads((ROOT / f"transfer-mtu{mtu}.json").read_text())["sequence"]))


if __name__ == "__main__":
    main()
