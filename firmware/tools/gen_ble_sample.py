#!/usr/bin/env python3
"""Build a deterministic BLE v1 transfer sample from the real Ogg sample."""
import json
import struct
import sys
import zlib
from pathlib import Path

MTU = 247
CHUNK = MTU - 3 - 13

def le16(v): return struct.pack('<H', v)
def le32(v): return struct.pack('<I', v)
def le64(v): return struct.pack('<Q', v)

def begin(item):
    return (bytes([0x10]) + le64(item['item_id']) + le64(item['session_id'])
            + bytes([item['type']]) + le64(item['start_utc_ms'])
            + le64(item['sample_offset']) + le32(item['sample_count'])
            + le32(item['content_length']) + le32(item['content_crc32']))

def data(item_id, offset, content):
    return bytes([0x11]) + le64(item_id) + le32(offset) + content

def end(item_id):
    return bytes([0x12]) + le64(item_id)

def status(state, battery, pending):
    return bytes([0x13, state, battery]) + le32(pending)

def control(op, payload=b''):
    return bytes([op]) + payload

def main():
    if len(sys.argv) != 3:
        print("usage: gen_ble_sample.py INPUT.ogg OUTDIR", file=sys.stderr)
        return 2
    ogg_path = Path(sys.argv[1])
    outdir = Path(sys.argv[2])
    outdir.mkdir(parents=True, exist_ok=True)
    ogg = ogg_path.read_bytes()
    crc = zlib.crc32(ogg) & 0xFFFFFFFF

    session_id = 0x0000000000000101
    start_utc = 1730000000000
    audio = dict(item_id=0x42, session_id=session_id, type=0x01,
                 start_utc_ms=start_utc, sample_offset=0, sample_count=64000,
                 content_length=len(ogg), content_crc32=crc)
    start = dict(item_id=0x40, session_id=session_id, type=0x03,
                 start_utc_ms=start_utc, sample_offset=0, sample_count=0,
                 content_length=0, content_crc32=0)
    marker = dict(item_id=0x43, session_id=session_id, type=0x02,
                  start_utc_ms=start_utc + 2000, sample_offset=32000,
                  sample_count=0, content_length=0, content_crc32=0)
    stop = dict(item_id=0x46, session_id=session_id, type=0x04,
                start_utc_ms=start_utc + 4000, sample_offset=64000,
                sample_count=0, content_length=0, content_crc32=0)

    frames = []
    def add(direction, name, blob, note=""):
        frames.append({"direction": direction, "name": name,
                       "hex": blob.hex(), "length": len(blob), "note": note})
        return blob

    hello = add("phone->device", "HELLO", control(0x00, bytes([0x01])),
                "subscription complete and MTU >= 64")
    ts_utc = 0x0000018BCFE5A3F0
    add("phone->device", "TIME_SYNC", control(0x01, le64(ts_utc)),
        "contract example; 0x%016X" % ts_utc)
    add("device->phone", "STATUS", status(0x01, 87, 3),
        "recording, battery 87%, 3 pending")
    add("phone->device", "ACK(0x42)", control(0x02, le64(0x42)),
        "contract example item id 0x42")
    add("phone->device", "RETRANSMIT(0x42)", control(0x03, le64(0x42)),
        "contract example item id 0x42")

    add("device->phone", "BEGIN SESSION_START", begin(start), "content_length=0")
    add("device->phone", "END SESSION_START", end(start['item_id']))
    add("phone->device", "ACK SESSION_START", control(0x02, le64(start['item_id'])))

    add("device->phone", "BEGIN AUDIO", begin(audio),
        "Ogg bytes from sample_4s_voice.ogg")
    off = 0
    while off < len(ogg):
        part = ogg[off:off + CHUNK]
        add("device->phone", "DATA AUDIO @%u" % off,
            data(audio['item_id'], off, part),
            "%u bytes, MTU %u -> max DATA content %u" % (len(part), MTU, CHUNK))
        off += len(part)
    add("device->phone", "END AUDIO", end(audio['item_id']))
    add("phone->device", "ACK AUDIO", control(0x02, le64(audio['item_id'])),
        "only after CRC32, fsync and DB commit")
    add("phone->device", "ACK AUDIO duplicate", control(0x02, le64(audio['item_id'])),
        "idempotent duplicate")

    add("device->phone", "BEGIN MARKER", begin(marker), "content_length=0")
    add("device->phone", "END MARKER", end(marker['item_id']))
    add("device->phone", "BEGIN KNOWN_GAP", begin(dict(
        item_id=0x45, session_id=session_id, type=0x05,
        start_utc_ms=start_utc + 4000, sample_offset=64000,
        sample_count=320, content_length=0, content_crc32=0)))
    add("device->phone", "END KNOWN_GAP", end(0x45))
    add("device->phone", "BEGIN SESSION_STOP", begin(stop), "content_length=0")
    add("device->phone", "END SESSION_STOP", end(stop['item_id']))

    # Verify the AUDIO reconstruction exactly.
    rebuilt = bytearray()
    for fr in frames:
        raw = bytes.fromhex(fr['hex'])
        if fr['name'].startswith("DATA AUDIO"):
            expect_off = len(rebuilt)
            assert struct.unpack_from('<I', raw, 9)[0] == expect_off
            rebuilt += raw[13:]
    assert bytes(rebuilt) == ogg
    assert (zlib.crc32(rebuilt) & 0xFFFFFFFF) == crc

    meta = {
        "contract": "FoloToy AI Passport BLE v1 (shared/ble-protocol.md)",
        "mtu": MTU,
        "max_data_content": CHUNK,
        "audio": {k: (hex(v) if isinstance(v, int) else v) for k, v in audio.items()},
        "audio_sha256": __import__('hashlib').sha256(ogg).hexdigest(),
        "frames": frames,
        "reconstruction": "OK (bytes equal, CRC32 matches)",
    }
    (outdir / "ble_transfer_sample.json").write_text(json.dumps(meta, indent=2) + "\n")

    lines = []
    lines.append("FoloToy AI Passport BLE v1 transfer sample")
    lines.append("Source Ogg: %s (%d bytes, CRC32 %08x, SHA-256 %s)" %
                 (ogg_path.name, len(ogg), crc, meta['audio_sha256']))
    lines.append("MTU %d, DATA content max %d" % (MTU, CHUNK))
    lines.append("")
    for fr in frames:
        lines.append("%-22s %-28s len=%3d  %s" %
                     (fr['direction'], fr['name'], fr['length'], fr['note']))
        h = fr['hex']
        for i in range(0, len(h), 64):
            lines.append("  " + h[i:i+64])
    lines.append("")
    lines.append("Reconstruction: %s" % meta['reconstruction'])
    (outdir / "ble_transfer_sample.txt").write_text("\n".join(lines) + "\n")

    # Coherent control-frame golden file using the contract's examples.
    golden = {
        "hello": hello.hex(),
        "time_sync_contract_example": control(0x01, le64(0x0000018BCFE5A3F0)).hex(),
        "ack_0x42": control(0x02, le64(0x42)).hex(),
        "retransmit_0x42": control(0x03, le64(0x42)).hex(),
        "status_recording_87_3": status(1, 87, 3).hex(),
        "begin_audio": begin(audio).hex(),
        "end_audio": end(0x42).hex(),
        "data_first_16": data(0x42, 0, ogg[:16]).hex(),
    }
    (outdir / "ble_golden_frames.json").write_text(json.dumps(golden, indent=2) + "\n")
    print("reconstructed", len(rebuilt), "bytes; CRC32 %08x; OK" % crc)
    print("wrote", outdir / "ble_transfer_sample.txt")

if __name__ == "__main__":
    sys.exit(main())
