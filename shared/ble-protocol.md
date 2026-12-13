# FoloToy AI Passport 蓝牙契约 v1

- 状态：**v1 冻结 / 唯一实现依据**
- 冻结日期：2026-11-24（2026-12-04 修订：明确 iOS 单端主线与屏幕 6 位配对码确认方式）
- 角色：iOS 手机（iPhone）为 GATT Central；AI Passport 设备为 GATT Peripheral。
- 字节序：**所有多字节整数均为小端序（LE）**。`u8/u32/u64` 分别表示无符号 8/32/64 位整数，无符号整数不采用补码。
- 时间：UTC Unix 毫秒，`u64`。未知时间为 `0`。
- 采样时间：音频统一 16 kHz 单声道；文中“样本数”均指 16 kHz PCM 样本数，1 秒 = 16000 样本。
- 本文件和 `shared/tests/` 下的固件/手机共用样例必须同步演进。任何改变字节布局、CRC 或状态机的修改都必须升级协议版本号，并先通知固件端。

## 0. 固件端同步事项（冻结时补全）

原始 v1 要求手机发送 `HELLO`，但没有给出 HELLO 的操作码和载荷。为让固件端可以当天开工，本文件将 HELLO 固定为：

```text
0x00 | protocol_version:u8
```

当前 `protocol_version = 0x01`，因此实际写入控制特征的值是 `00 01`。

这是本版唯一新增的线上字节定义；其余字节布局、CRC 和流程均按 v1 原文。固件端必须先完成本节和 `shared/tests/` 中 HELLO/BEGIN/DATA/END/STATUS 样例的互测。若固件已有不同 HELLO 定义，**不得自行兼容猜测**，应先在 `shared/FIRMWARE-SYNC.md` 记录并双方升级协议版本。

## 1. GATT 与安全

| 项 | 值 |
| --- | --- |
| Service UUID | `a6d04120-f803-4aa1-a85a-1a674f6885c0` |
| 控制特征 | `a6d04121-f803-4aa1-a85a-1a674f6885c0` |
| 控制特征属性 | Write With Response |
| 数据特征 | `a6d04122-f803-4aa1-a85a-1a674f6885c0` |
| 数据特征属性 | Notify |
| 数据 CCCD | 必须支持（手机写 `01 00` 订阅） |
| 配对 | 经设备屏幕 6 位 Passkey 确认的加密配对（NimBLE `BLE_SM_IO_CAP_DISP_ONLY`）；LE Secure Connections + MITM + bonding。禁止 Just Works / 明文链路。 |
| 目标平台 | iOS 17+（iPhone，Core Bluetooth Central） |

约束：

1. Peripheral 必须在广播中包含 Service UUID（或其 Service Data），便于 iPhone 按服务过滤。实际广播/扫描响应包格式不由本契约定死，但必须能被标准 BLE 扫描发现。
2. 建立连接后、访问特征前，链路必须已加密且已认证。手机只在已绑定（bonded）且链路加密时读写特征。未满足时手机断开并提示用户完成卡片确认配对。
3. 控制特征只允许 Central → Peripheral。数据特征只允许 Peripheral → Central Notify。不得反向传输。
4. 配对信息由 iOS 系统保存。协议去重键是本机的 Peripheral 身份（`CBPeripheral.identifier`）加条目 ID；同一条目 ID 在重新连接、进程重启后仍视为同一逻辑条目。
5. 配对使能由手机发起，固件负责要求 MITM。用户将设备屏幕显示的六位码输入 iOS 系统配对对话框。
6. 所有特征写操作必须使用 Write With Response；手机在收到 GATT 写完成回调后才能认为控制命令已送达。禁止 Write Without Response。

## 2. ATT MTU 与分片

1. 手机连接并完成加密配对后，订阅数据特征通知，由 Core Bluetooth 管理 ATT MTU 协商。
2. 协商后的**实际 MTU 必须 ≥ 64**。若实际 MTU < 64，手机不得发送 HELLO 或时间同步，断开并报“MTU 不足”。
3. 手机发送 HELLO 的发送条件：数据特征 CCCD 已订阅成功 **且** 实际 MTU ≥ 64。iOS 用 `maximumWriteValueLength(for: .withoutResponse) ≥ 61` 作为容量检查，实际 MTU 查看设备日志。控制写入仍使用 Write With Response。
4. ATT 通知头占 3 字节。数据特征每次 Notify 的 value 最大 `MTU - 3` 字节。
5. 一个 DATA 通知承载完整帧头加一段内容，即 content 最大长度 `MTU - 3 - 13 = MTU - 16` 字节（13 = 1 操作码 + 8 条目 ID + 4 字节偏移）。例如：
   - MTU 64：每个 DATA 内容最多 48 字节；
   - MTU 247：每个 DATA 内容最多 231 字节；
   - MTU 517：理论上每个 DATA 内容最多 501 字节。
6. 控制帧都很短，但同样不得超出 `MTU - 3`。HELLO 为 2 字节，时间同步/ACK/重传请求均为 9 字节。
7. 一次连接中只允许一个正在传输的条目。任何 BEGIN 到 END 之间不得插入另一个条目的 BEGIN/END/DATA。STATUS 可以在任意时刻插入，手机必须能接收；固件应尽量避免在 DATA 序列中穿插 STATUS。
8. DATA 必须按字节偏移单调不减地发送，允许拆成任意大小，但不得重叠、不得跳过。最后一个 DATA 的末尾必须恰好等于 BEGIN 的内容长度。
9. 本契约不要求手机对 Notify 进行额外分包；一个 Notify 就是一个完整协议帧。固件不得把一帧拆到多个 Notify。

## 3. 手机（Central）控制命令

控制命令写在控制特征，每次一个完整值，使用 Write With Response。控制帧之间没有总长度字段。

| 操作码 | 名称 | 载荷 | 总长 | 方向 | 语义 |
| --- | --- | --- | --- | --- | --- |
| `0x00` | HELLO | `protocol_version:u8` | 2 | 手机 → 设备 | 订阅成功且 MTU ≥ 64 后发送；当前版本 `0x01`。固件收到后应发一帧 STATUS。 |
| `0x01` | TIME_SYNC | `utc_ms:u64` | 9 | 手机 → 设备 | 手机当前 UTC 毫秒。连接后 HELLO 之后立即发送；连接期间至少每 10 分钟重发一次；手机校时变化后立即重发。设备用它维护后续条目的 UTC。 |
| `0x02` | ACK | `item_id:u64` | 9 | 手机 → 设备 | 条目内容已通过 CRC 校验、已持久化落盘并已提交数据库后才发送。固件可在收到后释放该条目。重复 ACK 必须幂等。 |
| `0x03` | RETRANSMIT | `item_id:u64` | 9 | 手机 → 设备 | 请求重新发送某条目。设备应放弃该条目的当前发送状态，从 BEGIN 重新发送；若条目已不存在则发最新 STATUS 即可。手机仅在校验失败或明确的传输状态不一致时使用，不得用于存储空间不足时催传。 |

时间同步样例：UTC 毫秒 `1795510800000`（`0x000001A20CC88E80`）小端为 `80 8E C8 0C A2 01 00 00`，整帧为 `01 80 8E C8 0C A2 01 00 00`。该值与 `shared/tests/vectors.json` 一致。

ACK/重传样例：条目 ID `101`（`0x65`）小端为 `65 00 00 00 00 00 00 00`，ACK 帧为 `02 65 00 00 00 00 00 00 00`；条目 ID `102` 的重传帧为 `03 66 00 00 00 00 00 00 00`。

## 4. 设备（Peripheral）通知帧

所有帧通过数据特征 Notify 发出。数据特征只有以下五种帧。

### 4.1 BEGIN（`0x10`）

```text
偏移  长度  字段
0     1     opcode = 0x10
1     8     item_id:u64
9     8     session_id:u64
17    1     type:u8
18    8     start_utc_ms:u64
26    8     sample_offset:u64
34    4     sample_count:u32
38    4     content_length:u32
42    4     content_crc32:u32
```

固定总长 **46 字节**。所有偏移相对于帧首。

- `item_id`：非 0，设备内单调递增且绝不复用。手机以“绑定设备 + item_id”去重。
- `session_id`：非 0。一次“开始录音 → 停止录音”为一个会话。设备重启后必须生成新的会话 ID。
- `type`：见下表。
- `start_utc_ms`：该条目的第一个样本对应的 UTC 毫秒；未知填 0。
- `sample_offset`：该条目第一个样本在会话内的样本偏移，从会话样本 0 开始计数。事件的位置也用它表达。
- `sample_count`：该条目覆盖的样本数。音频条目必须为实际 PCM 样本数；已知缺口条目为缺口长度；开始/停止/标记事件为 0。
- `content_length`：后续 DATA 内容总字节数。事件为 0，音频必须大于 0。
- `content_crc32`：内容完整字节流的 CRC32；见第 7 节。空内容为 0。
- BEGIN 本身不携带内容。收到 BEGIN 后手机建立临时文件并等待 DATA；在 END 和 CRC 校验通过前不得 ACK。

| type | 名称 | 内容 | sample_count | 语义 |
| --- | --- | --- | --- | --- |
| `0x01` | AUDIO | 独立可解码 Ogg Opus | > 0，实际 PCM 样本数 | 约 4 秒一段音频。 |
| `0x02` | MARKER | 空 | 0 | 用户/AI/设备标记，位置由 `sample_offset` 指示，时间由 `start_utc_ms` 指示。 |
| `0x03` | SESSION_START | 空 | 0 | 会话开始；`sample_offset` 必须为 0。 |
| `0x04` | SESSION_STOP | 空 | 0 | 会话停止；`sample_offset` 表示会话结束的排他样本位置。 |
| `0x05` | KNOWN_GAP | 空 | > 0，缺口样本数 | 设备明确知道的录音缺口（例如麦克风不可用），缺口从 `sample_offset` 开始。 |

事件帧（type 2/3/4/5）的 `content_length = 0` 且 `content_crc32 = 0`。START/STOP/MARKER 的 `sample_count = 0`；只有 KNOWN_GAP 用 `sample_count` 表示缺口长度。

会话约束：

1. 每个会话恰好有一个 SESSION_START 和一个 SESSION_STOP，且 START 的 `sample_offset = 0`。
2. 音频与已知缺口样本区间在会话内不得重叠。可以首尾相接，也可以出现未覆盖区间；未覆盖区间由手机识别为“传输/数据缺失”，与设备明确报告的 KNOWN_GAP 分开展示。
3. 事件可与音频区间共享边界。手机不得把 MARKER 当成音频。
4. SESSION_START 的 `start_utc_ms` 是该会话的基准时间。若为 0，则该会话 UTC 未知，手机只能按接收时间归档，不能伪造绝对时间。
5. 设备应先发 SESSION_START，再发音频/缺口/标记，最后发 SESSION_STOP；断线重传允许按条目补发，不要求会话内重排到达顺序。手机按 `sample_offset` 重建时间线。

### 4.2 DATA（`0x11`）

```text
偏移  长度
0     1     opcode = 0x11
1     8     item_id:u64
9     4     byte_offset:u32
13    N     content bytes（N ≥ 1）
```

总长 = `13 + N`，且 `总长 ≤ MTU - 3`。`byte_offset` 是该段在条目完整内容中的字节偏移。同一 item_id 的 DATA 只能出现在它的 BEGIN 之后、END 之前。内容不得为空。

### 4.3 END（`0x12`）

```text
0x12 | item_id:u64
```

固定 9 字节。设备必须在所有 DATA 已发送后发送 END。手机收到 END 后检查：

- 已接收字节总数等于 `content_length`；
- `byte_offset` 无跳空/重叠；
- 计算得到的 CRC32 等于 BEGIN 中的 `content_crc32`；
- 内容可落盘、可 fsync、数据库事务已提交。

全部通过后才发送 ACK。任何一项失败都不得 ACK，手机可以发送一次 RETRANSMIT 并丢弃临时文件。坏包不得进入转写队列。

### 4.4 STATUS（`0x13`）

```text
偏移  长度
0     1     opcode = 0x13
1     1     state:u8
2     1     battery_percent:u8
3     4     pending_count:u32
```

固定 7 字节。

- `state` 位定义：
  - bit0：正在录音；
  - bit1：缓存告急/存储告急；
  - bit2–7：保留，必须为 0。
- `battery_percent`：0–100；未知填 255。
- `pending_count`：设备上尚未收到手机 ACK 的持久化条目数，包含正在传输的条目。手机用它显示待同步条目数；ACK 后设备应尽快发新的 STATUS。
- STATUS 发送时机：收到 HELLO 后立即发一次；状态变化时发；连接期间至少每 30 秒一次。**STATUS 不是心跳超时的唯一依据。**
- 手机收到状态位 bit1 时显示设备缓存告急；不得自动删除本机数据。

## 5. 完整连接与传输状态机

```text
手机：
SCAN
 → CONNECT
 → 加密/绑定检查（不满足则配对或断开）
 → DISCOVER_SERVICE
 → SUBSCRIBE_DATA(CCCD)
 → REQUEST_MTU
 → (MTU < 64 ? 断开 : 发送 HELLO 00 01)
 → 发送 TIME_SYNC(当前 UTC)
 → READY（接收 STATUS / BEGIN / DATA / END）
 → 断线：指数退避重连，保留临时状态或清理半包
 → 收到已持久化条目重发时：校验/去重 → 重发 ACK（幂等）

设备：
收到 HELLO + TIME_SYNC
 → 发 STATUS
 → 选一条未 ACK 的条目
 → BEGIN
 → DATA × N（每包按实际 MTU 分片）
 → END
 → 等待 ACK
 → 收到 ACK：删除/标记已确认，继续下一条
 → 无 ACK 断线：保留条目，下次连接从 BEGIN 重传
 → 收到 RETRANSMIT：丢弃当前发送进度，从 BEGIN 重发该条目
```

### 5.1 重复包与重复 ACK

1. 手机按“绑定设备 + item_id”去重。已成功持久化的条目再次收到 BEGIN 时，不重新写文件；先核对 `content_length` 与 `content_crc32` 是否和已存记录一致。
2. 一致：手机立即重发 ACK（可以发生在该条目新的 DATA/END 到达之前），并忽略随后属于该 item_id 的 DATA/END。设备的 ACK 处理必须幂等。
3. 不一致：这说明设备复用了 item_id 或数据损坏。手机不覆盖原数据、不 ACK，记录协议冲突并通知用户；设备必须先解决 ID 冲突。该情况不得静默处理。
4. 手机进程在“文件已落盘、数据库已提交、ACK 尚未写入”之间被杀死是合法场景。重启后该条目标记为 `saved_unacked`；下次连接（甚至在设备重发前）应补发 ACK。设备重复发送同一条目也必须得到相同结果。
5. 手机在 ACK 的 GATT 写回调前掉线，不能假定设备已收到 ACK；保留 `saved_unacked` 状态，重连后补 ACK。

### 5.2 断线、半包与重传

1. 断线时任何未收到 END/未完成 CRC 校验的条目都必须丢弃临时数据和接收状态，不产生转录任务。设备保留未 ACK 条目并在下次连接重发。
2. 新连接不允许续传上一条未完成条目；必须从 BEGIN 重新开始。`byte_offset` 只在一个 BEGIN…END 周期内有效。
3. 手机可对 CRC 错误/长度错误发送 `RETRANSMIT`。为避免重传风暴，同一 item_id 在单个连接内最多自动请求 2 次，之后上报错误并等待用户处理。
4. 设备连接时不得主动重发已 ACK 的条目；若无法持久记录 ACK（例如极端存储故障），重复发送是允许的，由手机去重消化。
5. 手机不得发送“部分 ACK”或 NACK；v1 只有整条 ACK。

### 5.3 手机存储不足

1. 手机在 BEGIN 时和接收过程中检查可用空间与应用预留阈值。若空间不足，手机不落盘、不 ACK，并可以在上报用户后主动断开连接，避免继续消耗设备电量与流量。
2. 设备因没有 ACK 而保留条目，等手机腾出空间后重传。该路径不使用 RETRANSMIT 催促。
3. 手机释放空间时只能删除已超过用户设置的“原音保留期限”的本地音频；不得为了接收新条目擅自删除仍在保留期内、未导出的音频。删除后持久化清除结果再 ACK 新条目。
4. 若落盘失败发生在 END 之后，仍然不得 ACK；保留错误状态并显示在同步页。

## 6. 音频文件约束

1. 每个 AUDIO 条目是一个**独立可解码**的 Ogg Opus 容器，不允许跨条目拼 Opus 页。手机必须能单独播放任一条目。
2. 编码格式：源音频 16 kHz 单声道，Opus 编码，目标码率 14–24 kbps（语音 VBR/CBR 均可，按设备版本配置），帧长 20 ms。每条约 4 秒（200 个 20 ms 帧；最后一条可更短）。不得使用极高码率档；允许编码器在目标码率附近波动。OpusHead 的“input sample rate”字段必须写 16000；标准 Opus 解码器内部输出 48 kHz，这是容器/编解码器行为，不代表源时间线变成 48 kHz。手机端解码后按 16 kHz 做识别。
3. 每个文件必须含完整 OpusHead、OpusTags、音频页和 EOS 页。`content_length` 是完整 Ogg 文件字节数，`content_crc32` 是这整段字节的 CRC32。
4. `sample_count` 必须是该 Ogg 对应、以会话采样网格计的 PCM 样本数，按 16 kHz 计；`start_utc_ms` 对应第一个样本的 UTC。手机用它建立时间线，绝不能仅根据“约 4 秒”猜测位置。
5. iOS 侧会把相邻且连续的音频条目解码后合并成更大的语音窗口再做离线识别，以降低 4 秒边界切断句子的概率。合并与识别不改变原始条目和 BEGIN 元数据；回放和引用仍映射回原始样本偏移/UTC。
6. 空内容只允许出现在事件条目，且事件条目的 CRC 必须为 0。AUDIO 或 known gap 不能携带内容。

## 7. CRC32 与测试样例

- 使用 IEEE 802.3 标准 CRC32（多项式反射表示 `0xEDB88320`，初值 `0xFFFFFFFF`，结果异或 `0xFFFFFFFF`）。等价于 zlib/PNG 的 CRC32。
- 校验对象是 BEGIN 所描述条目的**完整内容字节流**，不是整个 BEGIN 帧。
- 空内容的 CRC32 固定为 `0x00000000`。
- Ogg 文件流本身包含 Ogg page 的内部 CRC，该内部 CRC 与协议 `content_crc32` 是两回事；两者都必须正确。
- 共用样例位于 `shared/tests/`，已生成的固定值为：HELLO `00 01`、TIME_SYNC `01 80 8E C8 0C A2 01 00 00`、STATUS（state=1, battery=87, pending=7）`13 01 57 07 00 00 00`。完整集合包含：
  - 帧级黄金样例（HELLO、TIME_SYNC、ACK、RETRANSMIT、BEGIN、DATA、END、STATUS 的十六进制字节与解析结果）；
  - 一段 16 kHz 单声道 Ogg Opus 样例（4 秒、约 24 kbps）；
  - 包含 BEGIN+DATA 分片+END 的完整传输记录；
  - 负样例：CRC 错误、截断 DATA、item_id 冲突、重复 BEGIN、空内容事件 CRC 为 0。
- 修改样例或契约时，iOS 与固件双方必须在同一变更中更新 `shared/tests/EXPECTED.md` 的校验记录；未同步前不得各自发布。

## 8. 兼容性与实现备注

- 协议版本通过 HELLO 的 `protocol_version` 携带。v1 只接受版本 `0x01`；未来扩展必须新增版本号，不得静默改变字段含义。
- 所有保留位/保留字节必须置 0，接收方必须忽略未知的保留位。
- 设备发出的 `item_id`、`session_id` 绝不重复使用。设备的持久化优先级：先落盘条目，再发送；收到 ACK 后才可回收。
- 手机对 STATUS、BEGIN、DATA、END 的解析必须是流式的；不得要求一次连接中所有条目按会话顺序到达。
- 设备侧已知缺口 vs 手机侧传输缺失：前者是 type 5，后者由手机从样本覆盖区间推导；两者在 UI 中必须使用不同文案。
- 心跳：BLE 链路断开由 Core Bluetooth 连接回调和超时检测；协议 v1 没有额外 PING。设备应定期发送 STATUS，使手机可更新电量和待传数，但手机不能仅因 30 秒未收到 STATUS 就宣布数据丢失。
