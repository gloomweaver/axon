#!/bin/bash
# Downloads the speech models and ONNX Runtime, and checks each against a known hash.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p models vendor
get() { # URL FILE SHA256
  if [ -f "$2" ] && [ "$(shasum -a 256 "$2" | cut -d' ' -f1)" = "$3" ]; then echo "have $2"; return; fi
  echo "get  $2"
  curl -fL --progress-bar -o "$2.part" "$1"
  [ "$(shasum -a 256 "$2.part" | cut -d' ' -f1)" = "$3" ] || { echo "$2 does not match its hash"; exit 1; }
  mv "$2.part" "$2"
}
wake=https://github.com/dscripka/openWakeWord/releases/download/v0.5.1
get $wake/melspectrogram.onnx models/melspectrogram.onnx ba2b0e0f8b7b875369a2c89cb13360ff53bac436f2895cced9f479fa65eb176f
get $wake/embedding_model.onnx models/embedding_model.onnx 70d164290c1d095d1d4ee149bc5e00543250a7316b59f31d056cff7bd3075c1f
get $wake/silero_vad.onnx models/silero_vad.onnx a35ebf52fd3ce5f1469b2a36158dba761bc47b973ea3382b3186ca15b1f5af28
# Hours of sound without a wake phrase, for training a new one in the app.
get https://huggingface.co/datasets/davidscripka/openwakeword_features/resolve/main/validation_set_features.npy models/validation_set_features.npy a56a8a0f8e0efb91900acc6de4c0cdf4c564842e8475a7d49b36c039e17a690f
get https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin models/ggml-large-v3-turbo-q5_0.bin 394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2
get https://github.com/yakhyo/gaze-estimation/releases/download/weights/mobileone_s0_gaze.onnx models/mobileone_s0_gaze.onnx 8b4fdc4e3da44733c9a82e7776b411e4a39f94e8e285aee0fc85a548a55f7d9f
ort=onnxruntime-osx-arm64-1.32.0
get https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/$ort.tgz vendor/$ort.tgz 8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043
[ -d vendor/$ort ] || tar -C vendor -xzf vendor/$ort.tgz
echo "Ready. Next: menubar/build-app.sh"
