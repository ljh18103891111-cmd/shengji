# 声记录音固件

`0.2.0-recorder` 面向 FoloToy AI Passport，使用 ESP32-C3、8 MiB Flash 和板载音频、按键、显示及电量管理驱动，无需 PSRAM。

- 音频为 16 kHz 单声道，libopus 1.5.2 固定点编码，目标 14 kbps 受限 VBR。每帧 20 ms，每段约 4 秒，封装为独立 Ogg Opus。
- [分区表](partitions.csv)给待确认音频预留 352 个 8 KiB 槽位，另有 2,048 个 128 B 元数据槽位。卡片只暂存尚未收到手机 ACK 的条目。
- 蓝牙使用 [BLE v1](../shared/ble-protocol.md)。卡片显示六位配对码，在 iPhone 上输入后进行同步。

## 编译固件

安装 ESP-IDF **v5.5.3** 及 esp32c3 工具链，确保可用 `git`、`rsync`、`bash` 和 `ninja`。首次构建需要获取 [锁定的组件](dependencies.lock)。从仓库根目录运行，按需替换本机的 ESP-IDF 路径。

```sh
IDF_PATH="$HOME/esp/esp-idf-5.5.3" ./firmware/tools/build_firmware.sh
```

脚本在无空格的临时目录中构建，产物写入 `dist/esp32/`。可用 `DIST_DIR` 指定产物目录。脚本只编译，不连接或刷写设备。

刷写前，请核对设备型号、Flash 容量与分区表，并单独备份原厂固件与待同步录音。主机测试无法验证硬件上的音频采集、屏幕、蓝牙断连补传或功耗。

## 主机测试

在仓库根目录运行，无需 ESP-IDF 或实际卡片。

```sh
cmake -S firmware/host -B firmware/host/build -DCMAKE_BUILD_TYPE=Release
cmake --build firmware/host/build --parallel
ctest --test-dir firmware/host/build --output-on-failure
```

四项测试覆盖协议解析、存储、传输和 Ogg 音频。可另行生成本地音频样例。

```sh
mkdir -p firmware/host/out
firmware/host/build/test_ogg firmware/host/out
firmware/host/build/gen_samples firmware/host/out
```

## 源码导航

- [components/folotoy_bsp](components/folotoy_bsp/) 包含板级驱动、上游版本和 DMA 深度补丁。
- [components/opus](components/opus/) 提供固件与 iOS 共用的编解码源码。
- [components/rec_core](components/rec_core/) 实现 CRC、协议帧、分段、暂存和重传。
- [main](main/) 负责采集、录音、存储写入、蓝牙、界面与设备配置。
- [host](host/) 和 [tools](tools/) 提供测试、样例生成及构建工具。
