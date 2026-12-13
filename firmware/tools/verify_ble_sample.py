#!/usr/bin/env python3
"""Independent check of the delivered BLE sample against the delivered Ogg."""
import hashlib
import json
import struct
import sys
import zlib
from pathlib import Path

d = Path(sys.argv[1])
meta = json.loads((d / "ble_transfer_sample.json").read_text())
ogg = (d / "sample_4s_voice.ogg").read_bytes()
rebuilt = bytearray()
seen_begin = False
for fr in meta["frames"]:
    raw = bytes.fromhex(fr["hex"])
    if fr["name"] == "BEGIN AUDIO":
        seen_begin = True
        assert raw[0] == 0x10
        assert struct.unpack_from('<Q', raw, 1)[0] == 0x42
    if fr["name"].startswith("DATA AUDIO"):
        assert seen_begin and raw[0] == 0x11
        assert struct.unpack_from('<Q', raw, 1)[0] == 0x42
        assert struct.unpack_from('<I', raw, 9)[0] == len(rebuilt)
        rebuilt += raw[13:]
    if fr["name"] == "END AUDIO":
        assert raw[0] == 0x12
assert seen_begin
assert bytes(rebuilt) == ogg, "content mismatch"
crc = zlib.crc32(rebuilt) & 0xFFFFFFFF
assert crc == zlib.crc32(ogg) & 0xFFFFFFFF
assert hashlib.sha256(ogg).hexdigest() == meta["audio_sha256"]
print("BLE sample verification: OK")
print("frames=%d audio_bytes=%d crc32=%08x sha256=%s" %
      (len(meta["frames"]), len(rebuilt), crc, hashlib.sha256(ogg).hexdigest()))
