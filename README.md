# Replay

A local macOS menu-bar audio and screen replay app, adapted from [CallTape](https://github.com/backpropghost/calltape) (source revision `bd883c2`). The included PolyForm Noncommercial license applies; commercial use requires permission. See LICENSE.

Replay captures system audio, your microphone, and optional main-display screen video into a rolling local buffer so you can save recent moments at any time. Audio clips save as three-channel AAC `.m4a` files (stereo system audio in left/right, microphone in the center) in `~/Music/Replay Clips`. Screen replay records HEVC up to 1080p at 15 fps alongside audio (as a `.m4a.mov` companion) or as standalone silent `.mov` files when audio is turned off.

macOS 15 or later is required. Replay needs Microphone and System Audio Recording access, plus Screen Recording access if you enable Screen replay. Open at login is optional. The microphone captures independently of a call's mute button.

## Recording, trimming, and search

- **Menu bar.** Pick a target duration (`30 sec`, `2 min`, `5 min`, or `1–60 min` up to your **Keep history** limit, 15 min by default) and press **Save clip** or Control–Option–R. The Audio and Screen bars scale proportionally against your selected duration, and clicking either label toggles that track on or off.
- **Clips window.** Open **Latest clip** or **Clips** to review saved audio, synced screen video, and transcripts. Filter across the top, click the waveform or any transcript sentence to seek, and use **Follow playback** after scrolling ahead.
- **Trimming.** Click **Trim** beside playback controls to drag handles or enter exact `m:ss` timestamps, preview the selection, and **Save a copy** while keeping the original untouched. Trimming a search match starts with up to 30 seconds around that passage.
- **Search.** Press Control–Shift–Space or choose **Search clips** to search saved transcripts. Use the arrow keys to pick a match, Return to play from its timestamp, Command–Return to inspect it paused in the library, and Escape to step back or close. Builds with the bundled MiniLM model also find related passages on-device (toggle **Search by meaning** in Settings).
- **Descriptive titles.** Transcribed clips can display a short title generated on-device (Apple's model when available, or a transcript excerpt). Choose **Edit title** to customize it without changing filenames.

## Storage, privacy, and pause behavior

- **Excluded apps.** In Settings under **Screen replay**, add apps to hide their windows from screen recording. Replay updates its capture filter when excluded apps launch or quit and pauses screen capture if an exclusion cannot be enforced. App exclusions hide windows on screen only; they do not block microphone audio, system audio, or macOS notifications.
- **Storage and cleanup.** Settings reports real on-disk space used by the rolling screen cache (`~/Library/Caches/Replay/ScreenReplay`) and saved clips (`~/Music/Replay Clips`). You can clear the rolling screen cache after confirming the exact size; saved clips are never deleted by cache cleanup. If free disk space drops below 512 MB, screen replay pauses cleanly instead of retrying continuously.
- **Audio buffers.** Replay supports three in-memory audio modes under **Advanced**: **AAC** (default, lowest memory, fastest saves), **FLAC** (lossless 16-bit in memory, encodes AAC on save), and **PCM** (uncompressed, ~259 MB for 15 minutes). Switching modes keeps existing history.
- **Pause vs quit.** Pausing freezes your current history so you can still save it; resuming keeps one previous session until you save or discard it. Quitting or crashing clears unsaved history, while saved clips stay on disk. Sleep pauses and attempts to resume on wake.
- **Synchronization.** Replay prefers a private Core Audio aggregate that shares one device clock between system audio and the microphone, falling back to independent clocks with a warning if unavailable.

## Build

Run `Replay/build.sh` with Xcode command-line tools. It signs `build/Replay.app` with your local Apple Development certificate. If several certificates are available, set `REPLAY_SIGN_IDENTITY` to the SHA-1 fingerprint before building.

If `build/SemanticAssets` contains the prepared MiniLM assets, the build bundles local semantic search. See [SEARCH-FEASIBILITY.md](SEARCH-FEASIBILITY.md) for asset preparation and benchmarks.

Run `Scripts/check.sh` to execute the automated test suite. Set `REPLAY_TEST_SEMANTIC_ASSETS` to exercise the MiniLM path. `Scripts/live-sync-check.sh` runs an explicit 12-second live audio device test (set `REPLAY_LIVE_SECONDS` up to 3600) and deletes its temporary clip.

## Verification status

Automated checks cover bounded queues, channel separation, packet-preserving AAC export, lossless FLAC/PCM retention, mode switching, synthetic audio/video sync, trimming, keyboard search, fail-closed app exclusions, and safe cache cleanup. They do not replace on-device checks for live Bluetooth swaps, physical sleep/wake, multi-display transitions, or long battery sessions.

Replay includes libFLAC 1.5.0 under its BSD-style license; the license is bundled with the application.
