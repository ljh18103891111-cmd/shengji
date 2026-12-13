# 样例期望值（冻结）

冻结日期：2026-11-25
契约：`shared/ble-protocol.md` v1
样例版本：`2024-07-17` SenseVoiceSmall-int8（在仓库根目录运行 `./ios/download-models.sh` 获取）

独立校验命令：

```bash
python3 shared/tests/verify_vectors.py
```

期望输出：

```text
vectors.json: OK
negatives.json: OK
transfer-mtu64.json: OK (7 items, 664 records)
transfer-mtu247.json: OK (7 items, 156 records)
All shared BLE vectors verified.
```

## CRC/Ogg 黄金值

| 音频 | 字节数 | content_crc32 | SHA-256 |
| --- | ---: | ---: | --- |
| seg-0.ogg | 11684 | `fe7a4c9d` | `9ef2105b41d4939825e4d2ac5a4b813135fd65de03706a2681c6c4877cc01de9` |
| seg-1.ogg | 10151 | `8f59ccdb` | `a1cf735fcd4b0e9b9de845cc9db5a3f0f14f6cfb34c7c0209441599c8668a449` |
| seg-2.ogg | 8897 | `e6f0102a` | `4dbf9c4d77a0c3d7419f91dcb729ca212067814a38a897779288280ba2f95902` |

- Ogg Opus：16 kHz 源（OpusHead input rate=16000），单声道，目标 24 kbps。
- 解码器输出 48 kHz 属于 Opus 正常行为，手机重采样到 16 kHz。
- 所有整数 LE。CRC32 为 IEEE/zlib 标准；空内容 CRC=0。
- HELLO=`00 01`。这是 v1 冻结时为缺失的 HELLO 操作码补全的定义。

## 验收边界

- `shared/tests/` 的阴性/阳性样例是协议与容器级依据，不代表真实 BLE 配对、ATT MTU 协商或 iPhone 锁屏行为。
- 固件回复与互相确认请写回 `shared/FIRMWARE-SYNC.md`。
