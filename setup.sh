#!/bin/bash
# Downloads ONNX Runtime and checks it against a known hash. Axon downloads its models itself.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p vendor
get() { # URL FILE SHA256
  if [ -f "$2" ] && [ "$(shasum -a 256 "$2" | cut -d' ' -f1)" = "$3" ]; then echo "have $2"; return; fi
  echo "get  $2"
  curl -fL --progress-bar -o "$2.part" "$1"
  [ "$(shasum -a 256 "$2.part" | cut -d' ' -f1)" = "$3" ] || { echo "$2 does not match its hash"; exit 1; }
  mv "$2.part" "$2"
}
ort=onnxruntime-osx-arm64-1.32.0
get https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/$ort.tgz vendor/$ort.tgz 8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043
[ -d vendor/$ort ] || tar -C vendor -xzf vendor/$ort.tgz
echo "Ready. Next: menubar/build-app.sh"
