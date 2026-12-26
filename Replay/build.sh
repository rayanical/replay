#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/private/tmp/audio-replay-clang-cache}"
identities=$(security find-identity -v -p codesigning | awk '/"Apple Development:/ {print $2}')
identity=${TIMEFOLD_SIGN_IDENTITY:-$identities}
if ! [[ "$identity" =~ ^[[:xdigit:]]{40}$ ]] || ! grep -Fqx "$identity" <<< "$identities"; then
    echo "Select one valid Apple Development certificate via TIMEFOLD_SIGN_IDENTITY (SHA-1 fingerprint)." >&2
    exit 1
fi
swift build --disable-sandbox -c release
app="$PWD/build/Timefold.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/AudioReplay "$app/Contents/MacOS/AudioReplay"
cp Replay/Info.plist "$app/Contents/Info.plist"
cp Replay/Timefold.icns "$app/Contents/Resources/Timefold.icns"
cp Sources/FLACCore/LICENSE.Xiph "$app/Contents/Resources/LICENSE.libFLAC.txt"
cp .build/checkouts/FluidAudio/LICENSE "$app/Contents/Resources/LICENSE.FluidAudio.txt"
cp Replay/THIRD-PARTY.txt "$app/Contents/Resources/THIRD-PARTY.txt"
assets="${TIMEFOLD_SEMANTIC_ASSETS:-$PWD/build/SemanticAssets}"
if [[ -d "$assets" ]]; then
    semantic="$app/Contents/Resources/SemanticSearch"
    frameworks="$app/Contents/Frameworks"
    mkdir -p "$semantic" "$frameworks"
    for file in minilm.onnx vocabulary.json LICENSE.ONNXRuntime.txt NOTICES.ONNXRuntime.txt LICENSE.MiniLM.txt; do
        cp "$assets/$file" "$semantic/$file"
    done
    cp "$assets/libonnxruntime.dylib" "$frameworks/libonnxruntime.dylib"
    codesign --force --sign "$identity" "$frameworks/libonnxruntime.dylib"
fi
codesign --force --entitlements Replay/entitlements.plist --sign "$identity" "$app"
codesign --verify --strict "$app"
printf 'Built %s\n' "$app"
