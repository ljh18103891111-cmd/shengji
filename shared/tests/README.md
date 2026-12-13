# 共用 BLE / 音频测试样例

iOS 与固件共用这组输入。生成脚本与独立校验脚本仅使用 Python 标准库。

## 文件

| 文件 | 用途 |
| --- | --- |
| `vectors.json` | 黄金帧、7 个会话条目、CRC/Ogg 元数据、HELLO/TIME_SYNC/ACK/STATUS |
| `transfer-mtu64.json` | 模拟 MTU 64 的完整 STATUS→BEGIN→DATA→END 与手机 ACK 序列（664 条记录） |
| `transfer-mtu247.json` | 同一会话在 MTU 247 下的分片（156 条记录） |
| `negatives.json` | CRC 错误、截断 DATA、偏移空洞、item_id 冲突、事件非零 CRC |
| `audio/seg-0.ogg` | 4.000 s，64000 样本，Ogg Opus 16 kHz 源、24 kbps |
| `audio/seg-1.ogg` | 4.000 s，64000 样本，Ogg Opus |
| `audio/seg-2.ogg` | 3.04025 s，48644 样本，Ogg Opus |
| `audio/session.wav` | 三段合并的 PCM 16 kHz 单声道输入，11.04025 s |
| `generate_vectors.py` | 从音频重新生成全部 JSON 样例 |
| `verify_vectors.py` | 独立重解析并校验帧长、偏移、CRC、ACK 顺序 |

## 生成与校验

```bash
python3 shared/tests/generate_vectors.py
python3 shared/tests/verify_vectors.py
```

校验预期：

```text
vectors.json: OK
negatives.json: OK
transfer-mtu64.json: OK (7 items, 664 records)
transfer-mtu247.json: OK (7 items, 156 records)
All shared BLE vectors verified.
```

## 样例会话

- 设备：`CC:3A:61:00:00:01`（仅作为样例标签，不进入线上帧）
- `session_id`：`0x1122334455667788`
- 会话起点 UTC：`2026-11-24T09:00:00Z`（`1795510800000`）
- 条目：

| item_id | type | sample_offset | sample_count | content |
| ---: | --- | ---: | ---: | --- |
| 100 | SESSION_START | 0 | 0 | 空 |
| 101 | AUDIO | 0 | 64000 | `seg-0.ogg` |
| 102 | AUDIO | 64000 | 64000 | `seg-1.ogg` |
| 103 | AUDIO | 128000 | 48644 | `seg-2.ogg` |
| 104 | MARKER | 96000 | 0 | 空 |
| 105 | KNOWN_GAP | 176644 | 8000 | 空（0.5 s 真实缺录） |
| 106 | SESSION_STOP | 184644 | 0 | 空 |

- 会话合计 184644 个 16 kHz 样本。
- 音频合成文本：
  - “今天下午三点开会，记得带电脑，会议地点在二楼会议室。”
  - “明天上午十点出发，别忘了带充电器。”
- 样例音频为 macOS TTS 合成普通话，只用于验证格式、合并、VAD、时间戳和可播放性；**不代表实际环境中的识别准确率**。

## 黄金控制帧

| 帧 | hex |
| --- | --- |
| HELLO v1 | `0001` |
| TIME_SYNC 1795510800000 | `01808ec80ca2010000` |
| ACK 101 | `026500000000000000` |
| RETRANSMIT 102 | `036600000000000000` |
| STATUS (state=1, battery=87, pending=7) | `13015707000000` |

## 负样例

- `crc_mismatch`：CRC 字段异或 1，DATA 内容仍有效；接收端必须在 END 后拒绝、不 ACK、请求重传。
- `truncated_data`：最后 DATA/END 缺失；断线时丢弃半包，无转写任务，设备下次从 BEGIN 重发。
- `offset_gap`：省略中间 DATA 但发送 END；接收端必须拒绝偏移跳空。
- `item_id_conflict`：已保存 item 101 后，用不同内容复用 101；接收端必须不覆盖、不 ACK，并上报冲突。
- `empty_event_nonzero_crc`：空 MARKER 带非零 CRC；必须拒绝。

## 联调范围

样例覆盖协议分片、CRC 和确认流程。实际配对、断链补传与锁屏接收需在卡片和 iPhone 上验证，详见[联调清单](../FIRMWARE-SYNC.md)。
