# Third-party notices

Axon's own code is under the [MIT license](LICENSE). The parts below keep their own terms.

## Inside Axon.app

| Part | License | Note |
| --- | --- | --- |
| [ONNX Runtime](https://github.com/microsoft/onnxruntime) 1.32.0, © Microsoft Corporation | MIT | Its full notices are in `ThirdPartyNotices.txt` of the release archive |
| [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift) 1.2.0, © Argmax, Inc. | MIT | Contains parts of [swift-transformers](https://github.com/huggingface/swift-transformers), © Hugging Face, under Apache 2.0 |
| [Whisper large-v3-turbo](https://github.com/openai/whisper) weights, © OpenAI, in [whisper.cpp](https://github.com/ggml-org/whisper.cpp) format | MIT | |
| [Silero VAD](https://github.com/snakers4/silero-vad), © Silero Team | MIT | |
| [MobileGaze](https://github.com/yakhyo/gaze-estimation) `mobileone_s0_gaze.onnx`, © 2025 Yakhyokhuja Valikhujaev | MIT | Pre-trained 3D gaze estimation model (Gaze360) |
| Eye tracking in `engine/Sources/AxonEngine/Gaze`, adapted from [GazeMirror](https://github.com/jscholler/GazeMirror), © 2026 Jerome Scholler, whose pupil finder adapts [GazeTracking](https://github.com/antoinelame/GazeTracking), © 2019 Antoine Lamé | MIT, [text below](#mit-license-of-gazemirror-and-gazetracking) | |
| [openWakeWord](https://github.com/dscripka/openWakeWord) `melspectrogram.onnx` and `embedding_model.onnx`, © David Scripka | **CC BY-NC-SA 4.0** | Not for commercial use |
| [openWakeWord features](https://huggingface.co/datasets/davidscripka/openwakeword_features) `validation_set_features.npy`, © David Scripka | **CC BY-NC-SA 4.0** | Used on your Mac to train your own wake phrase. Not for commercial use |
| `models/axon.onnx`, the "Axon" wake word | **CC BY-NC-SA 4.0** | Trained for this project on openWakeWord's validation features (CC BY-NC-SA 4.0) and on clips of the macOS system voices, which Apple licenses for personal, non-commercial projects |

The last three rows mean that **Axon.app as built here is not for commercial use**, even though its code is MIT.
To lift that, replace those four files with ones made from freely licensed audio. A wake phrase you train in the app is
made from the same features and system voices, so the same terms apply to it.

## Installed separately

| Part | License |
| --- | --- |
| [Ollama](https://github.com/ollama/ollama), [whisper.cpp](https://github.com/ggml-org/whisper.cpp), [cua-driver](https://github.com/trycua/cua) | MIT |
| [Tart](https://github.com/openai/tart) | Functional Source License 1.1 (becomes Apache-2.0 later). Free to use, but not to build a competing product |
| [Xpra](https://github.com/Xpra-org/xpra), only inside the Linux VM | GPL-2.0-or-later. Axon's own client for its protocol is written from scratch and shares no code with it |
| [Ubuntu](https://ubuntu.com/legal/open-source-licences) and GNOME apps, only inside the Linux VM | Various open-source licenses |
| macOS in a VM | Apple's license allows two extra copies on each Mac, for software development, testing, or personal non-commercial use |

Models that Ollama downloads have the license shown on their Ollama page.

## MIT license of GazeMirror and GazeTracking

Copyright (c) 2026 Jerome Scholler (GazeMirror)
Copyright (c) 2019 Antoine Lamé (GazeTracking)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
