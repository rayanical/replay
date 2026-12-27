#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/private/tmp/audio-replay-clang-cache}"
bin_dir="$(mktemp -d "${TMPDIR:-/tmp}/replay-check.XXXXXXXX")"
trap 'rm -rf "$bin_dir"' EXIT
export REPLAY_TEST_SCREEN_DIRECTORY="$bin_dir/screen-history"
swift build --disable-sandbox -c release
swiftc Sources/Replay/ReplayTimeline.swift Tests/TimelineCheck.swift -o "$bin_dir/timeline"
"$bin_dir/timeline"
build_dir="$(swift build --disable-sandbox -c release --show-bin-path)"
flac_dir="$build_dir/FLACCore.build"
grep -Ev "/(AudioReplay|FLACCore|RealtimeCore|SemanticCore)\.build/" "$build_dir/AudioReplay.product/Objects.LinkFileList" > "$bin_dir/asr-objects"
flac_objects=("$flac_dir"/ReplayFLAC.c.o "$flac_dir"/vendor/*.o)
clang -O2 -I Sources/FLACCore/include Tests/FLACCoreCheck.c "${flac_objects[@]}" -o "$bin_dir/flac-core"
"$bin_dir/flac-core"
swiftc -O -I "$flac_dir" Sources/Replay/SegmentStore.swift Sources/Replay/LosslessBuffer.swift Tests/LosslessBufferCheck.swift "${flac_objects[@]}" -o "$bin_dir/lossless"
"$bin_dir/lossless"
swiftc -O -I "$flac_dir" Sources/Replay/SegmentStore.swift Sources/Replay/LosslessBuffer.swift Sources/Replay/HybridBuffer.swift Tests/HybridBufferCheck.swift "${flac_objects[@]}" -o "$bin_dir/hybrid"
"$bin_dir/hybrid"
swiftc -O -I "$flac_dir" Sources/Replay/SegmentStore.swift Sources/Replay/LosslessBuffer.swift Sources/Replay/HybridBuffer.swift Tests/HybridConcurrentCheck.swift "${flac_objects[@]}" -o "$bin_dir/hybrid-concurrent"
"$bin_dir/hybrid-concurrent"
swiftc -O -I "$flac_dir" Sources/Replay/SegmentStore.swift Sources/Replay/LosslessBuffer.swift Sources/Replay/HybridBuffer.swift Tests/HybridRetentionCheck.swift "${flac_objects[@]}" -o "$bin_dir/hybrid-retention"
"$bin_dir/hybrid-retention"
swiftc -O -I "$flac_dir" Sources/Replay/SegmentStore.swift Sources/Replay/LosslessBuffer.swift Sources/Replay/HybridBuffer.swift Tests/QuickSaveCheck.swift "${flac_objects[@]}" -o "$bin_dir/quick-save"
"$bin_dir/quick-save"
swiftc -O Sources/Replay/SegmentStore.swift Sources/Replay/ClipOperations.swift Tests/ClipOperationsCheck.swift -o "$bin_dir/clip-operations"
"$bin_dir/clip-operations"
clang -O2 -std=c11 -I Sources/RealtimeCore/include -c Sources/RealtimeCore/RealtimeCore.c -o "$bin_dir/realtime.o"
clang -O2 -std=c11 -I Sources/RealtimeCore/include Tests/RealtimeCaptureCheck.c "$bin_dir/realtime.o" -framework CoreAudio -framework AudioToolbox -o "$bin_dir/realtime"
"$bin_dir/realtime"
swiftc -O -parse-as-library -I "$build_dir/Modules" -I .build/checkouts/FluidAudio/Sources/MachTaskSelfWrapper/include Sources/Replay/Transcription.swift Sources/Replay/Captions.swift Tests/TranscriptAudioCheck.swift -Xlinker -filelist -Xlinker "$bin_dir/asr-objects" -lc++ -o "$bin_dir/transcript-audio"
"$bin_dir/transcript-audio"
swiftc -O -D REPLAY_TESTING -parse-as-library Sources/Replay/ScreenExclusions.swift Sources/Replay/ScreenReplay.swift Tests/ScreenReplayCheck.swift -o "$bin_dir/screen-replay"
"$bin_dir/screen-replay"
"$bin_dir/screen-replay" --shifted
"$bin_dir/screen-replay" --freeze
# Exercise the real UI model and playback controller in isolated test processes.
clang -O2 -I Sources/SemanticCore/include -c Sources/SemanticCore/SemanticCore.c -o "$bin_dir/semantic.o"
checks=(DurationSettingsCheck PlaybackSeekCheck PrivacyStorageCheck ScreenSaveIntegrationCheck SearchOverlayCheck)
if [[ "${REPLAY_LIVE_RECOVERY:-0}" == 1 ]]; then checks+=(LiveRecoveryCheck); fi
for check in "${checks[@]}"; do
    swiftc -O -D REPLAY_RENDER -D REPLAY_TESTING -I "$build_dir/Modules" \
        -I .build/checkouts/FluidAudio/Sources/MachTaskSelfWrapper/include -I Sources/RealtimeCore/include -I "$flac_dir" \
        -I "$build_dir/SemanticCore.build" Sources/Replay/*.swift "Tests/$check.swift" "$bin_dir/semantic.o" "$bin_dir/realtime.o" "${flac_objects[@]}" \
        -Xlinker -filelist -Xlinker "$bin_dir/asr-objects" -lc++ -o "$bin_dir/$check"
    "$bin_dir/$check"
    if [[ "$check" == ScreenSaveIntegrationCheck ]]; then "$bin_dir/$check" --reconnect; fi
done
swiftc -O Sources/Replay/AudioRing.swift Tests/AudioRingCheck.swift -o "$bin_dir/ring"
"$bin_dir/ring"
swiftc -O Sources/Replay/ClockDriftCorrector.swift Tests/ClockDriftCheck.swift -o "$bin_dir/drift"
"$bin_dir/drift"
swiftc -O Sources/Replay/SegmentStore.swift Tests/SegmentStoreCheck.swift -o "$bin_dir/store"
"$bin_dir/store"
swiftc -O Sources/Replay/SegmentStore.swift Tests/ConcurrentSnapshotCheck.swift -o "$bin_dir/snapshots"
"$bin_dir/snapshots"
common=(Sources/Replay/AudioRing.swift Sources/Replay/ClockDriftCorrector.swift Sources/Replay/SegmentStore.swift Sources/Replay/LosslessBuffer.swift Sources/Replay/HybridBuffer.swift Sources/Replay/SynchronizedInput.swift Sources/Replay/CaptureEngine.swift)
for check in CapturePipelineCheck FailureRecoveryCheck ResumeCheck StereoCaptureCheck FallbackRateCheck; do
    swiftc -O -D REPLAY_TESTING -I Sources/RealtimeCore/include -I "$flac_dir" "${common[@]}" "Tests/$check.swift" "$bin_dir/realtime.o" "${flac_objects[@]}" -o "$bin_dir/$check"
    "$bin_dir/$check"
done
