# Development

Local build, testing, and packaging guide for **Replay**.

## Prerequisites

- **macOS 15 or later** (automatic Apple transcription and on-device title generation require macOS 26+)
- **Xcode Command Line Tools** (`swift`, `clang`, `iconutil`, `codesign`)
- A local **Apple Development** code-signing certificate in your Keychain

## Build the App Bundle

```sh
bash Replay/build.sh
```

`Replay/build.sh` compiles the release binary, copies `Info.plist`, `Replay.icns`, and third-party licenses into `build/Replay.app`, signs the bundle with `Replay/entitlements.plist`, and runs `codesign --verify --strict`.

### Environment Variables

| Variable | Purpose |
| --- | --- |
| `REPLAY_SIGN_IDENTITY` | 40-character SHA-1 fingerprint of the Apple Development certificate to use when multiple certificates exist in Keychain. |
| `REPLAY_SEMANTIC_ASSETS` | Path to prepared MiniLM ONNX assets (defaults to `build/SemanticAssets`). When present, `Replay/build.sh` bundles `minilm.onnx`, `vocabulary.json`, licenses, and signs `libonnxruntime.dylib`. |
| `REPLAY_TEST_SEMANTIC_ASSETS` | Path to prepared MiniLM assets used during `SearchOverlayCheck` to exercise the on-device semantic ranking path. |
| `REPLAY_LIVE_SECONDS` | Duration in seconds (up to `3600`) for `Scripts/live-sync-check.sh`. |
| `CLANG_MODULE_CACHE_PATH` | Optional Clang module cache override (defaults to `/private/tmp/audio-replay-clang-cache`). |

### Optional Semantic Search Assets

To bundle local MiniLM semantic search, see [SEARCH-FEASIBILITY.md](SEARCH-FEASIBILITY.md) and run `Scripts/prepare-semantic-assets.py` to populate `build/SemanticAssets`.

## Automated Tests

Run the full synthetic verification suite:

```sh
bash Scripts/check.sh
```

`Scripts/check.sh` builds the release product and compiles standalone verification targets covering:

- Timeline math and bar scaling (`TimelineCheck`)
- C11 real-time ring buffer & `libFLAC` lossless round-trips (`RealtimeCaptureCheck`, `FLACCoreCheck`, `AudioRingCheck`)
- Multi-epoch RAM retention, mode switching, and concurrent snapshots (`LosslessBufferCheck`, `Hybrid*`, `QuickSaveCheck`, `SegmentStoreCheck`, `ConcurrentSnapshotCheck`)
- Audio/video sync, screen segment rotation, and reconnect exports (`ScreenReplayCheck`, `ScreenSaveIntegrationCheck`)
- Clip trimming, stereo export, transcripts, captions, and keyboard search (`ClipOperationsCheck`, `TranscriptAudioCheck`, `PlaybackSeekCheck`, `SearchOverlayCheck`)
- Fail-closed app exclusions, idle-frame filtering, low-disk pause, and safe cache cleanup (`PrivacyStorageCheck`, `DurationSettingsCheck`)
- Clock drift and failure recovery (`ClockDriftCheck`, `CapturePipelineCheck`, `FailureRecoveryCheck`, `ResumeCheck`, `StereoCaptureCheck`, `FallbackRateCheck`)

> [!NOTE]
> The AAC and overlay tests interact with macOS audio and WindowServer services. They require an unlocked GUI session and may fail inside a restricted shell sandbox.

### Live Hardware Sync Check

Run an explicit 12-second live device capture test (deletes its temporary clip afterward):

```sh
bash Scripts/live-sync-check.sh
```

To include the live recovery test, run `REPLAY_LIVE_RECOVERY=1 bash Scripts/check.sh`. It opens the default audio devices, injects 12 rate-change notifications and checks that capture resumes with the same history. It does not change your device settings or save a recording. Actual Bluetooth handoffs and physical clock drift still require hardware testing.

## Project Layout

- `Sources/Replay/`: SwiftUI menu/settings, Clips library, search overlay, trimming, transcription, storage, and exclusion logic
- `Sources/RealtimeCore/`: C11 lock-free audio ring and real-time capture helpers
- `Sources/FLACCore/`: Embedded libFLAC 1.5.0 encoder/decoder wrapper (`ReplayFLAC.c`)
- `Sources/SemanticCore/`: ONNX Runtime C API wrapper for local MiniLM embeddings
- `Replay/`: `Info.plist`, entitlements, build script, and app icon assets (`Replay.icns`, `Replay.iconset`)
- `Tests/`: Standalone synthetic and integration check executables
- `Scripts/`: Test runner, live sync check, semantic benchmark, and asset preparation scripts
