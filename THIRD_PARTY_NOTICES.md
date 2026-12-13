# 第三方组件与测试数据

## 仓库内的第三方代码和字形

| 组件 | 来源与用途 | 许可 |
| --- | --- | --- |
| FoloToy AI Passport BSP | [上游源码](https://github.com/FoloToy/ai-passport/tree/8e9bfaf3c575e5c8f3107ac8cd04b4b1eb294fd1)的驱动子集，包含[音频 DMA 调整说明](firmware/components/folotoy_bsp/README.md) | [MIT，© 2026 FoloToy](firmware/components/folotoy_bsp/license/LICENSE.folotoy) |
| libopus 1.5.2 | [Xiph.Org 源码](https://github.com/xiph/opus/tree/ddbe48383984d56acd9e1ab6a090c54ca6b735a6)的[固定点实现](firmware/components/opus/README.md)，由 iOS 和固件共用 | [BSD 3-Clause 及相关声明](firmware/components/opus/opus/COPYING) |
| Noto Sans CJK SC Medium | [中文点阵](firmware/main/font_cjk.c)由[字体生成脚本](firmware/tools/generate_ui_font.py)生成，© 2014–2021 Adobe | [SIL Open Font License 1.1](firmware/main/LICENSE.font_cjk) |

## 构建时获取的依赖

- iOS 通过 Swift Package Manager 引用 [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) 和 [onnxruntime-libs](https://github.com/csukuangfj/onnxruntime-libs)。版本见 [Package.resolved](ios/AIPassport.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved)。
- 设备端使用 [ESP-IDF v5.5.3](https://github.com/espressif/esp-idf/tree/v5.5.3) 和 Espressif 的 button、esp_codec_dev、cmake_utilities 组件。版本见 [dependencies.lock](firmware/dependencies.lock)。

## 需单独获取的模型

[下载脚本](ios/download-models.sh)使用以下来源。模型和词表不包含在本仓库中。使用或再发布时请查看上游条款。

- [SenseVoiceSmall](https://huggingface.co/FunAudioLLM/SenseVoiceSmall)，Alibaba Group。使用 [2024-07-17 的 INT8 ONNX 转换版和词表](https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17)。参阅 [FunASR 模型许可](https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE)。
- [Silero VAD](https://github.com/snakers4/silero-vad)，Silero Team。使用 [sherpa-onnx 提供的 ONNX 文件](https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx)。参阅[上游许可](https://github.com/snakers4/silero-vad/blob/master/LICENSE)。

## 合成测试样例

[共享测试目录](shared/tests/README.md)中的普通话样例由 macOS 的 Tingting 语音合成，再用 ffmpeg 编码。音频与包含相同音频的蓝牙帧用于协议、解码和时间轴测试。它们不含用户录音，也不用于评估真人语音识别准确率。
