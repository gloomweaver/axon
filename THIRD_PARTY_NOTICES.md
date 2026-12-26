# Third-party notices

Axon's own code is under the [MIT license](LICENSE). The parts below keep their own terms.

## Inside Axon.app

| Part | License | Note |
| --- | --- | --- |
| [ONNX Runtime](https://github.com/microsoft/onnxruntime) 1.32.0, © Microsoft Corporation | MIT | Its full notices are in `ThirdPartyNotices.txt` of the release archive |
| [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift) 1.2.0, © Argmax, Inc. | MIT | Contains parts of [swift-transformers](https://github.com/huggingface/swift-transformers), © Hugging Face, under Apache 2.0 |
| `models/axon.onnx`, the "Axon" wake word | **CC BY-NC-SA 4.0** | Trained for this project on openWakeWord's validation features (CC BY-NC-SA 4.0) and on clips of the macOS system voices, which Apple licenses for personal, non-commercial projects |

## Downloaded when Axon first starts

| Part | License | Note |
| --- | --- | --- |
| [Whisper large-v3-turbo](https://github.com/openai/whisper) weights, © OpenAI, in [whisper.cpp](https://github.com/ggml-org/whisper.cpp) format, and in [Core ML format](https://huggingface.co/argmaxinc/whisperkit-coreml) by Argmax | MIT | |
| [Silero VAD](https://github.com/snakers4/silero-vad), © Silero Team | MIT | |
| [openWakeWord](https://github.com/dscripka/openWakeWord) `melspectrogram.onnx` and `embedding_model.onnx`, © David Scripka | **CC BY-NC-SA 4.0** | Not for commercial use |
| [Qwen3](https://ollama.com/library/qwen3) and [Qwen2.5-VL](https://ollama.com/library/qwen2.5vl), © Alibaba Cloud, through Ollama | Apache 2.0 | |

The wake word and the openWakeWord files mean that **Axon as built here is not for commercial use**, even though its code is MIT.
To lift that, replace those three model files with ones trained on freely licensed audio.

## Installed separately

| Part | License |
| --- | --- |
| [Ollama](https://github.com/ollama/ollama), [whisper.cpp](https://github.com/ggml-org/whisper.cpp), [cua-driver](https://github.com/trycua/cua) | MIT |
| [Tart](https://github.com/openai/tart) | Functional Source License 1.1 (becomes Apache-2.0 later). Free to use, but not to build a competing product |
| [Xpra](https://github.com/Xpra-org/xpra), only inside the Linux VM | GPL-2.0-or-later. Axon's own client for its protocol is written from scratch and shares no code with it |
| [Ubuntu](https://ubuntu.com/legal/open-source-licences) and GNOME apps, only inside the Linux VM | Various open-source licenses |
| macOS in a VM | Apple's license allows two extra copies on each Mac, for software development, testing, or personal non-commercial use |
