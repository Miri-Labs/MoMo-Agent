# 本地语音依赖

语音转录、说话人分段、声纹编码与环境声学识别统一由 Apple Silicon Mac 端的 `Packages/MoMoMacSpeech` 原生 Core ML 引擎承担。iPhone、Apple Watch 与 Android 端仅负责录音采集与上传，不打包或运行本地语音模型，也不再依赖 `sherpa-onnx` 或 ONNX Runtime。

## Mac 原生 Core ML 语音与声纹模型（`speech-coreml-v1`）

`Packages/MoMoMacSpeech` 运行四组原生 Core ML 模型：

| 模型 | 用途 | 许可 |
| --- | --- | --- |
| MOSS-Transcribe-Diarize 0.9B Core ML | 联合语音识别与说话人分段、聊天语音听写 | [Apache 2.0](Licenses/APACHE-2.0.txt) |
| ReDimNet2+ LMFT B6 Core ML | 192 维说话人声纹编码 | MIT |
| Silero VAD v6 Core ML | 语音端点检测（CPU 执行） | [MIT](Licenses/Silero-MIT.txt) |
| Audio Spectrogram Transformer (MIT AST) Core ML | 声学环境识别（失败时回退 Apple SoundAnalysis） | BSD-3-Clause |

- **官方权重发布**：Hugging Face [`xilanhua12138/MoMo-Agent-Mac-Speech-CoreML`](https://huggingface.co/xilanhua12138/MoMo-Agent-Mac-Speech-CoreML)（总计 39 个运行文件，约 1.41 GB，固定提交与 SHA-256 清单见 [`mac-speech-coreml-v1.json`](../../Packages/MoMoMacSpeech/Sources/MoMoMacSpeech/Resources/mac-speech-coreml-v1.json)）。
- **自动下载**：`MoMoAgentMac` 启动检测到 `~/Library/Application Support/MoMoAgent/Agent/models/speech-coreml-v1/` 缺件时自动断点续传下载并逐文件校验 SHA-256；也可在 Mac「设置 → 声纹与转录」查看进度或重试。
- **命令行准备**：

```sh
uv run Native/SpeechVendor/prepare-mac-speech-models.py
# 国内镜像：
HF_ENDPOINT=https://hf-mirror.com uv run Native/SpeechVendor/prepare-mac-speech-models.py
# 仅校验已有目录：
uv run Native/SpeechVendor/prepare-mac-speech-models.py --verify-only
```

- **从上游源码本地导出**：
  - `Tools/SileroVADCoreML/export_silero_vad_coreml.py`
  - `Tools/ReDimNetCoreML/export_redimnet2_coreml.py`
  - `Tools/MOSSCoreML/export_moss_coreml.py`
  - `Tools/AudioSetASTCoreML/export_ast_audioset_coreml.py`

## 许可说明

详细模型来源与许可声明见 [SpeechModelNotices.txt](Licenses/SpeechModelNotices.txt)。仓库应用源码许可（AGPL-3.0-only）不改变模型权重各自的上游许可。
