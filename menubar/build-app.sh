#!/bin/bash
# Builds menubar/dist/Axon.app with everything in it except Ollama, whisper-server and Tart.
# With --no-voice it leaves out the speech models, so ./setup.sh is not needed. That is enough for axon mcp.
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd .. && pwd)"
voice=1
if [ "${1:-}" = "--no-voice" ]; then voice=; fi
if [ -n "$voice" ] && ! [ -d "$root/vendor" ]; then echo "Run ./setup.sh first, or build with --no-voice."; exit 1; fi
# Separate packages, separate build folders: they build side by side.
swift build -c release --package-path ../daemon & daemon=$!
swift build -c release --package-path ../engine & engine=$!
swift build -c release
wait $daemon; wait $engine
app=dist/Axon.app
rm -rf "$app"
mkdir -p "$app/Contents/"{MacOS,Helpers,Resources}
cp .build/release/axon-app "$app/Contents/MacOS/Axon"
cp ../engine/.build/release/axon "$app/Contents/Helpers/axon"
res="$app/Contents/Resources"
cp -R .build/release/axon-engine_AxonEngine.bundle "$res/"
cp ../daemon/.build/release/axon-daemon ../engine/.build/release/axon-relay .build/release/axon-linux-view "$res/"
if [ -z "${AXON_SIGN_ID:-}" ]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q '"Axon Local"'; then
    sign="Axon Local"
  else
    sign="-"
  fi
else
  sign="$AXON_SIGN_ID"
fi
if [ -n "$voice" ]; then
  # -L follows the version symlink, -c shares disk blocks with the originals.
  cp -L ../vendor/onnxruntime-osx-arm64-1.32.0/lib/libonnxruntime.dylib "$res/"
  mkdir "$res/models"
  cp ../models/axon.onnx "$res/models/" # Axon downloads the others when it first starts
  [ -f ../models/validation_set_features.npy ] && cp -c ../models/validation_set_features.npy "$res/models/" || true
  [ -f ../models/mobileone_s0_gaze.onnx ] && cp -c ../models/mobileone_s0_gaze.onnx "$res/models/" || true
  codesign --force --sign "$sign" "$res/libonnxruntime.dylib"
fi
.build/release/axon-app --icon "$res/Axon.icns"
cp ../LICENSE ../THIRD_PARTY_NOTICES.md "$res/"
cat > "$app/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.axon.app</string>
<key>CFBundleName</key><string>Axon</string>
<key>CFBundleExecutable</key><string>Axon</string>
<key>CFBundleIconFile</key><string>Axon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.4.0</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Axon listens for its name and for dictation. Audio stays on this Mac.</string>
<key>NSAudioCaptureUsageDescription</key><string>Axon removes what your Mac is playing from the microphone, so it hears you over videos and music. Audio stays on this Mac.</string>
<key>NSCameraUsageDescription</key><string>With eye tracking on, Axon uses the camera to see where on the screen you are looking. Pictures are never saved and never leave this Mac.</string>
<key>NSLocalNetworkUsageDescription</key><string>Axon talks to its sandbox VM, which macOS treats as a device on your local network.</string>
<key>NSAppTransportSecurity</key><dict>
<key>NSAllowsLocalNetworking</key><true/>
<key>NSExceptionDomains</key><dict><key>192.168.64.0/24</key><dict><key>NSExceptionAllowsInsecureHTTPLoads</key><true/></dict></dict>
</dict>
</dict></plist>
P
codesign --force --sign "$sign" "$res/axon-daemon" "$res/axon-relay" "$res/axon-linux-view" "$app/Contents/Helpers/axon"
codesign --force --sign "$sign" "$app"
echo "$app (signed with: $sign)"
