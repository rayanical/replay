#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/private/tmp/audio-replay-clang-cache}"
bin_dir="$(mktemp -d "${TMPDIR:-/tmp}/timefold-live-check.XXXXXXXX")"
trap 'rm -rf "$bin_dir"' EXIT
clang -O2 -std=c11 -I Sources/RealtimeCore/include -c Sources/RealtimeCore/RealtimeCore.c -o "$bin_dir/realtime.o"
swiftc -O -I Sources/RealtimeCore/include Sources/Replay/AudioRing.swift Sources/Replay/SegmentStore.swift Sources/Replay/SynchronizedInput.swift Tests/SynchronizedInputLiveCheck.swift "$bin_dir/realtime.o" -o "$bin_dir/live-check"
"$bin_dir/live-check"
