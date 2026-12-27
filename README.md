<p align="center">
  <img src="Replay/Replay-source.png" alt="Replay icon" width="96" height="96" />
</p>

<h1 align="center">Replay</h1>

<p align="center">
  <strong>Instant retroactive audio and screen replay for macOS. 100% local, keyboard-first, and built for zero clutter.</strong>
</p>

<p align="center">
  <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B-111111?style=flat-square" />
  <img alt="Swift + C" src="https://img.shields.io/badge/Swift%20%2B%20C11-Native-F05138?style=flat-square" />
  <img alt="100% Local" src="https://img.shields.io/badge/Processing-100%25%20On--Device-2EA043?style=flat-square" />
</p>

Replay lives quietly in your macOS menu bar, keeping a rolling buffer of your system audio, microphone, and optional screen video. When something worth keeping happens, hit a shortcut to save the last 30 seconds, 2 minutes, or up to an hour, then search, jump to the exact word, and trim a clean copy without ever uploading a byte to the cloud.

---

## Features

- **Retroactive capture from the menu bar.** Save the trailing `30 sec`, `2 min`, `5 min`, or any duration up to your configured history limit (`1–60 min`, 15 min default) with **Save clip** or `⌃⌥R`. Toggle Audio and Screen independently right from the track labels.
- **Synced Clips library and in-place trimming.** Review saved audio, screen video, and clickable transcripts in one window. Click **Trim** to drag handles or type exact `m:ss` timestamps, preview the cut, and save a separate copy while keeping the original untouched.
- **Keyboard-first search (`⌃⇧Space`).** Pull up a compact floating search bar from any app to search saved transcripts by exact words or meaning (via an optional bundled on-device MiniLM model). Use arrows to pick a result, `Return` to play from that timestamp, `⌘↩` to inspect in the library, and `Esc` to step back.
- **Automatic transcripts and descriptive titles.** Saved clips transcribe locally with separate source labels (microphone vs. system audio) and generate concise on-device titles without altering filenames.
- **Fail-closed privacy and real storage control.** Exclude sensitive apps (like password managers or messaging apps) from screen recording. Replay updates its capture filter live as apps open or close and pauses screen capture if an exclusion cannot be enforced. Settings shows real on-disk cache and clip sizes with one-click rolling cache cleanup that never touches saved clips.

> [!NOTE]
> App exclusions hide windows from screen replay only; they do not block microphone audio, system audio, or macOS notifications. Pausing keeps your rolling history available to save; quitting clears unsaved history while saved clips remain in `~/Music/Replay Clips`.

---

## Engineering Highlights & Tech Stack

Replay is built natively in **Swift, SwiftUI, AppKit, and C11** with no Electron wrapper and no cloud dependencies.

| Area | Architecture & Design Choices |
| --- | --- |
| **Real-Time Audio (`RealtimeCore`, Core Audio)** | Captures stereo system output and microphone via a private Core Audio aggregate device sharing a single hardware clock (with an automatic independent-clock drift-correction fallback). Audio callbacks run in C11 with lock-free ring buffers, with zero heap allocations, locks, or file I/O on the real-time thread. |
| **Hybrid Multi-Epoch RAM Buffer (`FLACCore`, `HybridBuffer`)** | Keeps rolling audio entirely in RAM across live switches between **AAC** (default, 192 kbps packet ring), embedded **libFLAC 1.5.0** (lossless 16-bit blocks), and **PCM**. Pure AAC saves copy compressed packets directly with zero re-encoding; snapshots are immutable so capture continues uninterrupted during export. Saves preserve 3 separated channels (C/L/R MPEG 3.0 B: mic center, stereo system L/R). |
| **Zero-Copy Screen Replay (`ScreenCaptureKit`, HEVC)** | Records main-display HEVC (up to 1080p at 15 fps), filtering non-`.complete` `SCStreamFrameInfo.status` frames so static desktops stay compact (~42 MB real rolling cache on a 1470×956 desktop). Uses 5-second segment rotation, hard-linked immutable snapshots, `AVAssetExportPresetPassthrough`, and PID-verified fail-closed `SCContentFilter` updates. |
| **On-Device Retrieval (`SemanticCore`, ONNX Runtime)** | Combines trigram-indexed literal search with optional INT8-quantized MiniLM embeddings executed directly through the ONNX Runtime C API (`~2 ms` warm p95 scoring), paired with Apple's on-device `SpeechAnalyzer` and `FoundationModels` for word-timed transcripts and titles. |

### Measured Footprint (Apple M2, 15-minute rolling buffer)

- **Audio capture CPU:** `0.08%` of one core in FLAC mode / `0.64%` in AAC mode, with `0` rolling audio disk writes.
- **Save latency:** `~11.6 ms` for a 15-minute packet-preserving AAC save; `~0.92 s` for a 15-minute HEVC passthrough movie export.
- **Rolling screen storage:** `~42 MB` real on-disk desktop cache (ScreenCaptureKit naturally suppresses unchanged frames to 12–18 frames per 5-second segment).

---

## Building & Development

Requirements: **macOS 15+**, Xcode Command Line Tools, and a local Apple Development signing certificate.

For build instructions, semantic model asset preparation, environment variables, and the full automated test suite, see **[DEVELOPMENT.md](DEVELOPMENT.md)**.

---

Adapted from [CallTape](https://github.com/backpropghost/calltape) (`bd883c2`). Licensed under the included PolyForm Noncommercial license (commercial use requires permission; see [LICENSE](LICENSE)). Bundles libFLAC 1.5.0 under its BSD-style license.
