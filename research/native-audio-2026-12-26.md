# Timefold performance and compression, 2026-12-26

Keep Swift and C. Choose the rolling codec according to how often users save. Test lower output bitrates separately. No Rust or Blood implementation was timed.

## Rolling audio and save latency

At revision `6a077d2`, [RealtimeCore](../Sources/RealtimeCore/RealtimeCore.c) handles device callbacks in C. [LosslessBuffer](../Sources/Replay/LosslessBuffer.swift) sends five-second blocks to [libFLAC](../Sources/FLACCore/TimefoldFLAC.c). [HybridBuffer.export](../Sources/Replay/HybridBuffer.swift#L132) copies packets for a single AAC epoch ending at the snapshot boundary. Other saves feed decoded samples to [Apple’s AAC encoder](../Sources/Replay/SegmentStore.swift#L53). Eliminating FLAC decoding alone would still leave the AAC encode.

| History | Append CPU seconds | Snapshot payload MB | Export wall ms | Saved MB |
| --- | ---: | ---: | ---: | ---: |
| FLAC | 0.059 | 3.43 | 594 | 1.26 |
| PCM | 0.0035 | 17.57 | 550 | 1.26 |
| AAC | 0.713 | 1.14 | 0.95 | 1.20 |

Medians of six rotating-order runs on an eight-core arm64 Mac with Swift -O and C -O3. A temporary harness appended 3,050 identical 960-frame chunks at 48 kHz, with separate 450, 550 and 250 Hz sine waves at 0.15 amplitude. It took the last 60 seconds of 61 seconds and timed export to a fresh local M4A. All 18 files reopened with three channels and 2,880,000 frames. Export ranges were 586–801 ms for FLAC, 539–557 ms for PCM and 0.85–3.09 ms for AAC. Append CPU ranges were 58–63, 3.36–4.32 and 700–742 ms respectively.

Payload sums include retained history outside the selection and exclude allocation overhead. Export excludes snapshot creation, UI, screen muxing and durable disk flush. This isolates buffer work and says little about live battery use or speech quality. No microphone, screen or personal recordings were used.

## FLAC settings

A temporary copy of the C wrapper varied only the compression level. Six rotating batches of five encodes per setting used 240,000 frames of three-channel signed 16-bit PCM. All 270 decodes matched byte for byte. Values below are bytes per block.

| Signal | Level 0, current | Level 3 | Level 5 |
| --- | ---: | ---: | ---: |
| Silence | 3,722 | 1,091 | 1,091 |
| Tones at 450, 550 and 650 Hz | 294,784 | 267,647 | 267,647 |
| Full-range pseudorandom noise | 1,442,468 | 1,440,737 | 1,440,737 |

On tones, mean CPU time per block ranged from 4.64 to 4.76 ms at level 0, 5.67 to 5.83 at level 3 and 6.14 to 6.30 at level 5. Test level 3 on representative speech and music before changing defaults. For noise, consider keeping PCM when FLAC exceeds 1,440,000 bytes. Measure resident memory separately because the C encoder doubles allocation capacity and Swift retains the returned allocation.

## Next experiments

1. Keep FLAC as the balanced default. For frequent saves, try the existing AAC mode. Check live-edge lag and sustained CPU on long calls.
2. For smaller shared files, compare 128 and 160 kb/s with the [192 kb/s stereo sharing copy](../Sources/Replay/ClipOperations.swift#L33). Listen for speech clarity during overlap. Keep the original three-channel recording intact.
3. For screen recordings, compare [H.264 at 3 Mb/s](../Sources/Replay/ScreenReplay.swift#L146) with HEVC at lower rates. Check text readability, hardware encoding, dropped frames, power, playback compatibility and passthrough export. Target bitrate alone cannot predict file size.

## Blood

The [official target matrix](https://github.com/anomalyco/blood/blob/dev/docs/targets.md) lists macOS arm64 as CI-tested, with `staticlib` and `cdylib` output and a macOS 15 floor matching Timefold. The project describes its 0.0.23 release as pre-alpha in its [release notes](https://github.com/anomalyco/blood/releases). That maturity and potential toolchain churn are significant integration risks. The target matrix establishes output formats, not that a particular Swift-facing ABI, callback, runtime initialization or real-time allocation behavior works. Verify those with a pinned-version prototype before committing to it. The cited target documentation tracks the moving dev branch.

## Rust

Rust's [macOS target documentation](https://doc.rust-lang.org/rustc/platform-support/apple-darwin.html) lists Apple Silicon as tier 1. Its [linkage reference](https://doc.rust-lang.org/stable/reference/linkage.html) recommends `staticlib` for embedding in a non-Rust application. Native system dependencies may still need explicit linking. The [Rustonomicon](https://doc.rust-lang.org/nomicon/ffi.html) documents C ABI exports and callbacks, and explains that foreign pointers and declarations require careful unsafe boundary handling. Expose C-compatible types and explicit ownership. Prevent unwinding across the ABI.

If a profile identifies a CPU-heavy loop, compare a Rust static library behind the existing C interface with optimized Swift or C on the same input. Keep device ownership and UI in the current app. Require identical output, no additional callback allocations and a repeatable end-to-end gain before adding a second toolchain.
