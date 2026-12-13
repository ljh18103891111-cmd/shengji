<p align="center">
  <img src="ios/App/Assets.xcassets/AppIcon.appiconset/Icon.png" width="92" alt="声记应用图标">
</p>

# 声记 · Shengji

声记是一款能在 iPhone 上离线转写的语音日记。你可以直接用手机录音，也可以从 FoloToy AI Passport 卡片同步录音和标记。按日期回看时，点一下转写段落的时间，就能听到对应的原声。

当前开源版本为 **0.2.0**，包含 iPhone 应用、ESP32-C3 录音固件和两端共用的蓝牙协议。无需购买卡片或配置 AI 服务即可试用录音与转写。

## 在 iPhone 上运行

准备好装有 Xcode 的 Mac，使用 Git 克隆完整仓库。iOS 工程通过符号链接与固件共用 libopus 源码，请保留两个目录的相对位置。

```sh
git clone https://github.com/ljh18103891111-cmd/shengji.git
cd shengji
./ios/download-models.sh
open ios/AIPassport.xcodeproj
```

1. 下载脚本会从 Hugging Face 和 GitHub 获取 SenseVoice Small INT8、词表及 Silero VAD，合计约 229 MiB，并校验 [SHA-256](shared/tests/MODEL_SHA256.txt)。模型文件不随源码发布。
2. 等待 Xcode 解析 Swift 包，选中 `AIPassport` 方案和 iOS 17 以上的 iPhone 模拟器或真机。真机运行需选择自己的签名团队和可用的 Bundle ID。详见 [iPhone 构建与使用](ios/README.md)。
3. 打开「设置 → 导入模拟样例 → 开始模拟」。回到「时光」，找到带「模拟」标记的约 11 秒普通话录音，等待转写完成，点时间回听。也可以在「设置 → 转录模型」中手动开始。

## 连接录音卡片

配套固件面向使用 8 MiB Flash 的 FoloToy AI Passport（ESP32-C3）。卡片将录音编码为独立的 Ogg Opus 片段。手机通过蓝牙接收、校验并保存后，向卡片确认收妥。中途断开连接时，卡片保留尚未确认的条目，等待下次连接补传。

- [固件构建与主机测试](firmware/README.md)介绍 ESP-IDF 版本、分区和构建命令。
- [BLE v1 协议](shared/ble-protocol.md)定义数据帧、确认与重传流程。[测试样例](shared/tests/README.md)包含两种 MTU 的完整传输和错误帧。
- 运行构建脚本不会刷写设备。更换固件前请备份原厂固件和未同步的录音，确认硬件和分区布局匹配。

## 数据与隐私

录音、回听和离线转写可以在手机上完成。小时总结、每日回顾和对话等功能可在「设置 → AI 与隐私边界」中单独启用。启用后，相关文本或提问会发给你配置的服务端。API 密钥保存在 iOS 钥匙串中。录音前请征得在场人员同意。

提交问题时，请用合成样例复现，避免上传真实录音、转写文本、设备标识、密钥或签名配置。

## 运行测试

从仓库根目录运行。以下命令不需要录音卡片或转写模型，Swift 测试需要 macOS 和 Xcode。

```sh
python3 shared/tests/verify_vectors.py
xcrun swift test --package-path ios
cmake -S firmware/host -B firmware/host/build -DCMAKE_BUILD_TYPE=Release
cmake --build firmware/host/build --parallel
ctest --test-dir firmware/host/build --output-on-failure
```

## 许可证

声记原创代码采用 [MIT 许可证](LICENSE)。本项目独立开发，使用了 FoloToy 的板级支持代码。libopus、字形、模型和其他依赖各自的来源及许可见 [第三方声明](THIRD_PARTY_NOTICES.md)。
