# 声记 iPhone 应用

`AIPassport.xcodeproj` 的 Scheme 为 `AIPassport`。部署目标为 iPhone（iOS 17 及以上）。iOS 26 及以上的底栏使用 SwiftUI Liquid Glass，较早版本使用半透明材质。

工程通过本地 Swift Package 使用仓库已有的 libopus 源码。离线转写使用 sherpa-onnx 2.0.3、位于 `ios/Resources/models/` 的 SenseVoice Small INT8 与 Silero VAD。

## 准备模型

从仓库根目录运行 `./ios/download-models.sh`，然后用 Xcode 打开 `ios/AIPassport.xcodeproj`。模型文件和词表放在本机，不要提交到 Git。重新下载前，先把校验失败的文件移出模型目录。

如果已有兼容模型，可按 [SHA-256 清单](../shared/tests/MODEL_SHA256.txt) 中的相对路径放置三个文件，再运行下载脚本验证。模型的来源和上游许可见[第三方声明](../THIRD_PARTY_NOTICES.md)。

## 安装

1. 连接并解锁 iPhone，信任 Mac，开启手机「设置 → 隐私与安全性 → 开发者模式」。
2. 在 Xcode Settings → Accounts 登录 Apple 账户，在 AIPassport target 的 Signing & Capabilities 选择 Team，并按需修改 Bundle Identifier。本地也可在 `LocalSigning.xcconfig` 设置 `DEVELOPMENT_TEAM`。
3. 在 Xcode 选择 iPhone 并运行。首次使用 Personal Team 时，如手机提示，在「设置 → 通用 → VPN 与设备管理」信任开发者。Personal Team 的签名配置到期后需重新构建安装。

## 日常使用

- 首页通过今天、昨天、前天和月历切换日期。日期上的圆点表示当天有录音。小时摘要、24 小时时段和每日回顾会显示在同一天的首页。
- 「设置 → 外观」可以选择白天模式、黑夜模式或跟随系统。
- 自动转录默认开启。持续录音每同步满约 15 分钟就排队转录，收到录音结束条目后会处理尾段。未结束的录音在 20 秒没有新音频时也可排队。转录按批次保存进度。锁屏时由 iOS 安排后台任务，重新打开应用会自动补转。
- 完成 AI 连接验证并开启自动整理后，小时总结和重点会在转录完成后生成并保存。过往日期的每日回顾也会自动整理。点有来源的重点可以回听原话。
- 对话页右上角可新建聊天或查看聊天历史。每条对话保存自己的消息和日期范围，可在重新打开应用后继续追问。搜索支持按指定日期、最近 7 天或最近 30 天筛选。

## 真机联调

1. 在「时光」点右上角的设备按钮 →「扫描附近设备」→ 选中卡片。若 iPhone 弹出蓝牙配对，在手机输入卡片屏幕上的六位码。卡片若已连接其他手机，先断开原连接。
2. 卡片短按 OK 开始录音，约 1 分钟后长按 OK 停止。在「时光」选择对应小时并点「回听原音」。记录两端条目、ACK、总样本数与原音时长。
3. 锁屏录音 10 分钟，解锁后核对该区间的入库日志、ACK 和实际缺口。再从系统设置断开并恢复蓝牙，核对补传和录音条目去重。「设备明确缺录」来自固件，「待补传」来自手机样本覆盖范围。
4. 音频同步后开启飞行模式。自动转录会在应用可运行时处理待转录的音频。「设置 → 转录模型」也提供手动立即转录。点转录段落左侧的时间可按样本位置回听。
5. 「设置 → AI 与隐私边界」可调整供应商、API 地址和模型 ID，粘贴 Key，并在「检查连接并保存」后开启需要的功能。实际账号在 iPhone 上验证。Keychain 保存密钥，发送范围由对应功能的开关控制。

「设备 → 同步与诊断记录」记录 Core Bluetooth 的 ATT 写入容量代理值与最大实收通知长度。实际 ATT MTU 由卡片日志确认。所有控制命令使用 Write With Response。联调日志可分享，也可用 `devicectl device copy from` 获取应用容器中 `Library/Application Support/AI Passport/Sync.log`。

## 本机复测

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
python3 shared/tests/verify_vectors.py
xcrun swift test --package-path ios
xcodebuild -project ios/AIPassport.xcodeproj -scheme AIPassport \
  -destination 'generic/platform=iOS' -derivedDataPath ios/DerivedData \
  CODE_SIGNING_ALLOWED=NO build
```

通过 App 内「设置 → 导入模拟样例」可跑完整的接收、中文转写和回听流程，样例在时间轴上标注「模拟」。Xcode 的 AIPassport UI Testing 在 iPhone 模拟器运行同一流程。用例启动时设置 `PASSPORT_UI_TEST_SILENT_PLAYBACK=1`，音频照常解码并检查播放器启动状态，测试期间播放器音量为零。
