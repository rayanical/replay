# Build the next version of Replay

Implementation brief · 26 December 2026 · baseline `aa76b81` · macOS 15+ · Swift, SwiftUI, AppKit

**All 6 phases are complete.** Phase 6 finished the dark/light visual pass, VoiceOver/keyboard/Increase Contrast polish across Menu, Settings, Clips, and Search, aligned `README.md` with actual defaults (`AAC` buffer, pause-preserves-history, screen exclusions, real storage cleanup), and verified the full suite.

The end-to-end test is a conversation about a release date. Save the last two minutes after screen capture reconnects. Search for “rollout”, jump to the sentence at 1:14, and save a 30-second copy. The original must remain playable. The copy must accurately describe which parts have video.

This document supersedes the delivery order in [the November roadmap](ROADMAP.md). Its sync evidence and longer-term experiments remain useful. Check the current source before relying on older README claims about FLAC, pausing, or screen formats.

## Start here

1. Read the repo instructions and check `git status --short` and `git log -1 --oneline`. Preserve unrelated changes. Compare newer commits with this baseline.
2. Run the [verification workflow](#verification-and-delivery) on the baseline. Reproduce the target scenario with synthetic data. Capture the current native UI at its actual size.
3. Write a failing check for the first missing behavior. For the remaining Phase 4 work, start with source isolation in an exported copy.
4. Implement the smallest working path from capture through save and playback. Keep capture running during export. Verify the saved files independently of UI success messages.
5. Review the rendered result and failure states. Commit each verified phase separately. Record measurements, unresolved risks, and the next step. Keep temporary renders, logs, and recordings out of Git.

### What already ships

All Swift filenames below resolve under [Sources/Replay](Sources/Replay/) unless otherwise specified.

| Surface | Current behavior and entry points |
| --- | --- |
| Menu and settings | [AudioReplay.swift](Sources/Replay/AudioReplay.swift) hosts the menu. [ReplayModel.swift](Sources/Replay/ReplayModel.swift) owns recording, frozen history, settings, and export. [GlobalShortcut.swift](Sources/Replay/GlobalShortcut.swift) handles keyboard commands. |
| Audio | [CaptureEngine.swift](Sources/Replay/CaptureEngine.swift) coordinates synchronized input and independent-clock fallback. [HybridBuffer.swift](Sources/Replay/HybridBuffer.swift) retains history across mode switches. [SegmentStore.swift](Sources/Replay/SegmentStore.swift) copies encoded AAC packets for eligible saves. [LosslessBuffer.swift](Sources/Replay/LosslessBuffer.swift) stores FLAC or PCM blocks. |
| Screen | [ScreenReplay.swift](Sources/Replay/ScreenReplay.swift) records the main display to temporary HEVC segments, up to 1080p at 15 fps. Five-second rotations, hard-linked snapshots, and passthrough export keep saving inexpensive. Audio comes from the existing recorder. |
| Library | [ClipLibrary.swift](Sources/Replay/ClipLibrary.swift) manages cached discovery, playback, per-clip work, rename, and Trash. [ClipLibraryView.swift](Sources/Replay/ClipLibraryView.swift) presents filters, the clip list, the player, and the transcript. [ReviewMedia.swift](Sources/Replay/ReviewMedia.swift) assembles the playback timeline and generates previews. [ClipOperations.swift](Sources/Replay/ClipOperations.swift) creates stereo copies. |
| Retrieval | [SearchOverlay.swift](Sources/Replay/SearchOverlay.swift) plays timestamped results. [Transcription.swift](Sources/Replay/Transcription.swift) contains source-labelled transcripts, timed words, and literal matching. [SemanticSearch.swift](Sources/Replay/SemanticSearch.swift) adds optional local related results. [ClipTitles.swift](Sources/Replay/ClipTitles.swift) separates titles from filenames. [Captions.swift](Sources/Replay/Captions.swift) aligns subtitles with trimmed video. |

### Preserve these decisions

- Keep the existing Swift app and native C audio path. Keep allocations, file I/O, model inference, and UI updates out of real-time callbacks. Revisit languages only after profiling a specific bottleneck.
- Default to 192 kbps AAC, 48 kHz, with system stereo and microphone center. Keep explicit FLAC and PCM preferences under **Advanced**. Existing saved audio is AAC in every mode. Mixed buffer epochs may require re-encoding.
- Keep screen recording optional and HEVC-only for new recordings. Preserve playback of older H.264 clips. Default history is 15 minutes, adjustable from 1 to 60 minutes. Quick save defaults to two minutes with Control–Option–R. Search defaults to Control–Shift–Space.
- Audio remains usable if video, captions, naming, or transcription fail. Keep failed background work local to its clip. Respect explicit pause, screen disable, and macOS Stop Sharing. Automatic recovery must never override them.
- Pausing freezes history. Resuming can retain one previous session. Protect it until successful save or confirmed discard. Quitting clears unsaved history. Do not imply recovery after a crash.
- Keep local processing and the existing file layout. Audio clips use a primary M4A in `~/Music/Replay Clips`. The Audio and Screen labels toggle capture independently. Screen-only saves are standalone silent MOVs. Keep these distinct from `.m4a.mov` companions and skip transcription and stereo export for silent clips. Resolve associated files through the existing helpers. Preserve titles, transcripts, video, timing metadata, and captions through rename and Trash. Protect user-edited titles from late model results.

## Phase 1 — Make recording and saves trustworthy (complete)

Completed in `7bff64e`. The release build and full automated suite passed. Synthetic exports verified 120 seconds of audio with 42 seconds of video starting at 1:18, full coverage for the final 30 seconds, and playable audio after video failure. Live device changes, sleep/wake, and permission revocation still need a controlled Mac session. The installed app was unchanged.

**User outcome** — Before pressing Save, I know what will be in my clip. Afterward I can open it without hunting through the library.

1. Derive one read-only timeline summary from the capture and screen writer queues. Include the session identity, audio time range, known interruptions, usable video intervals, requested duration, and paused state. Use media timestamps on the same clock. The current screen state alone cannot establish coverage.
2. Calculate the selection against the latest exportable audio frame. Clamp to available history. Intersect it with confirmed video intervals. Distinguish unknown coverage from zero coverage. Recompute at snapshot time and report the actual result if coverage changed.
3. Keep the native menu near its current 340-point width. Put capture state and **Pause** at the top. Show the available time and selected range above a compact timeline. Use blue for selected audio and green for video coverage. Pair both with text. Use plain bars until real amplitude data is available. Never ship a fabricated waveform.
4. Keep 30 seconds, 2 minutes, 5 minutes, and access to all other supported durations. Make the primary button say exactly what it will save. Keep the button stationary during progress and recovery. A shorter clip should still be savable with one keystroke.
5. Provide a persistent **Latest clip** row with duration and media coverage. Open the exact saved clip. Show a short confirmation and a distinct partial-success state. Keep filenames and transcript text private when the menu is closed. Prevent duplicate jobs from a repeated shortcut while the same save is pending.
6. Check space before large writes and handle failures during the write. Keep the selection and any valid audio. Offer a concrete action such as **Open clips folder**. Explain when rolling history can expire. Avoid promising a retry will save the same moment unless the snapshot is retained and bounded.

Extend [DurationSettingsCheck](Tests/DurationSettingsCheck.swift), [ScreenSaveIntegrationCheck](Tests/ScreenSaveIntegrationCheck.swift), [ResumeCheck](Tests/ResumeCheck.swift), and [QuickSaveCheck](Tests/QuickSaveCheck.swift). Add deterministic interval tests independent of SwiftUI.

| Scenario | Acceptance check |
| --- | --- |
| 15 min audio, last 42 s of video, request 2 min | Show “2 min audio · final 42 sec on screen”. Save 120 s of audio and approximately 42 s of video. Video starts at audio time 1:18. |
| Same history, request 30 s | Both tracks cover the selection. No partial warning. |
| Only 18 s available, request 2 min | Offer the available 18 s. Preserve the user's preferred duration for future saves. |
| Silence, device change, or sleep | Silence remains valid. Show recording only after fresh frames. Keep short gaps visible while selected. Preserve recoverable history after a longer interruption. |
| Screen permission denied, restored, then explicitly stopped | Audio continues. No repeated permission dialogs. Recovery clears the warning. Stop Sharing keeps screen off. Reject stale async completions. |
| Disk full, duplicate shortcut, or failed video export | No phantom clip or duplicate. Reveal playable audio if present. Preserve the previous session when its export is incomplete. |

The existing watchdog checks once per second. Stalled audio detection is around four seconds with a ten-second resume-gap limit. Screen retries back off from two to thirty seconds. Missing permission is checked quietly every two seconds. Retain these safeguards unless real-device evidence supports a change.

## Phase 2 — Make clips immediately reviewable (complete)

**User outcome** — Opening the latest clip takes me straight to playback, with audio, screen, and transcript in sync.

1. Use the existing library selection. Put filters across the top, the clip list on the left, and playback and transcript on the right. Start with **All clips**, **Today**, **Yesterday**, **Audio only**, and **With screen**. Defer favorites and collections until their identity survives file operations.
2. Show title, capture date, duration, and available media in each row. Give loading, empty library, no matches, and per-clip failures distinct messages. Keep rename, reveal, retry, stereo copy, and Trash discoverable.
3. Give one player authority over time and audio. Use the full audio timeline. Map screen time through `ScreenCaptionTiming.audioOffset`. Before or after the video range, show “Audio only” instead of a stale frame. Never play both audio tracks at once.
4. Move transcript navigation next to playback. A sentence click seeks. Playback highlights the active sentence. Suspend automatic scrolling while the user reads elsewhere. Offer **Follow playback** to rejoin. Keep selection and playhead through refreshes.
5. Generate real waveform summaries and thumbnails lazily, off the main thread, with bounded memory. Invalidate them when the source changes. Avoid new persistent copies of sensitive content by default.

**Pass when** the 1:14 match shows audio only in the Phase 1 fixture. At 1:20 the video should be about two seconds in. Scrubbing across the boundary in either direction must work while playing and paused. Test missing video, absent timing metadata, an older H.264 clip, a changed file, and a failed transcript. Extend [PlaybackSeekCheck](Tests/PlaybackSeekCheck.swift) and the screen integration tests.

The reconnect test decodes a frame at 1:20 and seeks between 1:14 and 1:20 in both playback states. A native window check also covered H.264, a corrupt transcript, and refresh during review. Clips without reliable timing use audio playback and offer **Open screen externally**. Preview data stays in memory. Verify manual scroll and **Follow playback** with a long transcript on a physical Mac.

## Phase 3 — Find the exact moment

**User outcome** — I can search for a remembered phrase, compare results, and return to my place using the keyboard.

1. Keep search scoped to saved clips. Rank literal results first. Label semantic matches **Related**. Show the actual passage, source, title, and timestamp. Avoid invented answers. Preserve exact search when the optional model is absent or disabled.
2. Keep the global overlay fast. Enter plays the selected moment. Provide a separate route to inspect a result in the library. Within the library, Escape from details restores the query, selection, scroll position, and keyboard focus. Escape from the overlay dismisses it.
3. Cancel obsolete work on typing and close. Keep loading distinct from no results. Check for stale matches after rename, deletion, transcript replacement, and model unload.
4. Choose **Trim** while inspecting a match to start with up to 30 seconds around the passage. Adjust the range before choosing **Save a copy**.

**Pass when** “rollout” opens the sentence “Let’s move the rollout to Thursday morning” at 1:14. Arrow keys, Return, Escape, and repeated queries must work without a mouse. Include unrelated queries that should return nothing. Extend [SearchOverlayCheck](Tests/SearchOverlayCheck.swift) and [SemanticRankingFixtures.json](Tests/SemanticRankingFixtures.json). Use a separate held-out set for cutoff changes.

The native keyboard check covers Return to play, Command–Return to inspect, and Escape to restore the query and selection. A separate 45-result window check preserved the scroll position and focus after inspection. With MiniLM assets present, the search check also toggles the model and replaces a transcript without changing its creation date. Escape during trimming cancels the selection first. A second Escape returns to search.

## Phase 4 — Save and share an excerpt safely

**User outcome** — I can share the relevant 30 seconds while keeping the original and controlling which sources leave my Mac.

Use half-open intervals in the audio timebase. Compute in frames or rational media time. Round only the displayed labels.

```text
length = min(30 seconds, audioDuration)
start = clamp(matchTime - length / 2, 0, audioDuration - length)
end = start + length
videoStart = max(start, originalVideoStart)
videoEnd = min(end, originalVideoEnd)
videoDuration = max(0, videoEnd - videoStart)
newVideoOffset = videoStart - start    # only when videoDuration > 0
```

- For multiple disjoint intervals, intersect each separately. Preserve gaps. Never concatenate unrelated passages silently. If coverage cannot be represented by the current single-offset metadata, offer audio-only or an explicitly identified contiguous interval.
- Show the exact start and end before writing. Offer adjustable trim handles after the fixed-window action works. For a source shorter than 30 seconds, offer the whole clip or suppress a redundant copy.
- Start with a new private staged file and a collision-safe destination. Keep the original intact. Clean up failed and cancelled writes. Verify sample boundaries and HEVC keyframes before choosing passthrough. If the requested cut needs re-encoding, report measured cost and verify the decoded boundary.
- Offer compatible stereo, microphone only, system only, or silent video where feasible. Omitted sources must be absent from exported tracks, transcript text, subtitles, and metadata. Never rely on muting playback alone. Preview exactly what will be shared. Require the user to initiate sharing.
- Rebase timed words and captions to the new origin. Omit text outside the selection. If a cue crosses the boundary without word timings, omit it or regenerate it from the excerpt.

**Pass when** a 1:14 match on a 4:44 clip yields 0:59–1:29. For a 120-second clip with video at 78–120 seconds, cuts at 0–30, 65–95, and 90–120 yield 0, 17, and 30 seconds of video. The middle copy starts video 13 seconds in. Verify source isolation with distinct microphone and stereo tones. Compare the original bytes before and after. Extend [ClipOperationsCheck](Tests/ClipOperationsCheck.swift), [TranscriptAudioCheck](Tests/TranscriptAudioCheck.swift), and [StereoCaptureCheck](Tests/StereoCaptureCheck.swift).

## Phase 5 — Reduce background cost and protect privacy (complete)

**User outcome** — I can leave Replay running and understand what it captures, how long it stays, and what consumes disk space.

### Measured screen capture findings (27 Dec 2026, Apple M2, 8 cores)
- **Live ScreenCaptureKit behavior:** Sampling 11 live 5-second HEVC segments from Replay on a 1470×956 desktop showed `ScreenCaptureKit` already skips unchanged frames (`12–18` frames per 5s instead of 75; `175–265 KB` per segment, `42 MB` total rolling cache vs `168 MB` static estimate).
- **Synthetic 5-trial interleaved 1080p15 benchmarks (idle, typing, scrolling, motion):**
  - Skipping idle/duplicate frames cut idle CPU `0.0549s -> 0.0204s` (2.7×) and bytes `30.8 KB -> 3.2 KB` (9.6×), and cut typing CPU `0.0657s -> 0.0285s` (2.3×) and bytes `47.5 KB -> 15.5 KB` (3.1×) with zero regression on scrolling.
  - Longer keyframe interval (`kf75` vs `kf30`) fell inside run-to-run noise across idle, typing, scrolling, and motion and was dropped.
  - `ScreenReplay.isCompleteFrame` now filters non-`.complete` `SCStreamFrameInfo.status` buffers without adding a redundant pixel diff pass.
- **Storage & low disk:** [StorageUsage.swift](Sources/Replay/StorageUsage.swift) measures active rolling cache, paused/previous cache, and saved clips lazily when Settings opens; explicit cache cleanup never touches `~/Music/Replay Clips` or follows symlinks and guards against watchdog/save races (`isClearingCache`). Low disk (`< 512 MB`) pauses screen capture (`ScreenState.paused`) instead of retrying every 30s.
- **Fail-closed app exclusions:** [ScreenExclusions.swift](Sources/Replay/ScreenExclusions.swift) persists excluded apps by bundle ID, checks running instances by PID against `SCShareableContent.applications` (catching multi-instance launches), serializes `SCStream.updateContentFilter` updates across launch/quit and startup races, drops incoming frames while a filter update is in flight, and fails closed to `.paused` if an exclusion cannot be enforced. Settings states plainly that exclusions hide app windows only (not microphone, system audio, or notifications).
- **Remaining risks:** `didLaunchApplicationNotification` fires after macOS spawns a new process, so a brief window frame could appear before the launch notification arrives; live multi-display and physical secret-window tests remain manual checks.

## Phase 6 — Polish and release (complete)

**User outcome** — Every state is understandable with a keyboard, assistive technology, or a quick glance.

- **Visual pass (dark mode primary + light mode check).** Audited menu, settings, clips library, and search overlay across normal and edge states (errors, paused low disk, long titles, empty states). Added secondary-color hierarchy to clip list dates/durations, single-line truncation on clip detail metadata, and a subtle hairline border on the floating search panel so it separates cleanly against dark windows.
- **Keyboard and accessibility.** Added `⌘,` (open Settings) and `⌘[` (leave Settings, avoiding Escape collisions with shortcut recording and confirmation dialogs), larger hit targets on icon buttons, VoiceOver labels across the menu bar icon, track bars (`% of selected duration`), playback/trim controls (including `accessibilityAdjustableAction` on trim handles), search rows (preserving matched text), and clip actions. Added Increase Contrast borders on duration chips, search selection, track bars, and search panel (refreshed live on show); verified Reduce Motion compliance.
- **Docs alignment.** Rewrote [README.md](README.md) to match real shipped defaults (`AAC` default buffer, pause preserves history, trim, search, fail-closed app exclusions, real storage reporting and safe cache cleanup).
- **Remaining manual checks:** Live VoiceOver walkthrough, physical multi-display exclusion test, and clean upgrade on a second Mac.

## Research behind the plan

### Interaction references and prototype findings

| Reference | Apply to Replay |
| --- | --- |
| [Raycast Clipboard History](https://www.raycast.com/core-features/clipboard-history) | Use a keyboard-first retrieval surface. Keep previous content searchable and actions close to the result. |
| [Apple Screenshot](https://support.apple.com/en-ie/guide/mac-help/mh26782/27/mac/27) | Give the completed item an immediate action. Prefer a quiet latest-clip row over a popup on every save. |
| [Apple Voice Memos](https://support.apple.com/en-ie/guide/voice-memos/vmac7e39c22e/mac) | Show trim bounds and preserve the original through a separate copy. |
| [Apple M2 media engine](https://support.apple.com/en-us/111867) | The test Mac exposes hardware H.264, HEVC, and ProRes encoding. Its installed AV1 and VP9 encoders were software paths. No matched AV1 or VP9 capture comparison was run. |

The disposable study used sample data and simulated saves. It exercised 728-pixel dark and 360-pixel light layouts at 2×, including a scenario selector outside the menu. That selector and the synthetic waveform are test fixtures. Omit them from the app.

- An independent review caught low contrast, identical legend marks, weak confirmation, and a scrubber that implied real playback. Match legend colors to their tracks, label coverage in text, and make the new clip identifiable.
- Keyboard tests exposed a lost query on Escape and an Enter key that triggered a second action. Retest both in AppKit. A render exposed a 30-second copy claiming 89 seconds of video. The Phase 4 intersection tests cover this defect.
- Save and footer positions stayed fixed across 45 sampled animation frames per layout. This checks geometry only. Native playback, visual flicker, real editing, assistive technology, and comprehension by new users remain unverified.

### Audio evidence on Apple M2

Five trials per mode with repeated synthetic speech, noise, and stereo system signal. Figures are medians. Resource trials used the synthetic capture pipeline after warm-up. File sizes come from the capture trials. Save timings come from separate snapshot-to-file trials. CPU is process CPU seconds divided by represented audio seconds, expressed as a percentage of one core. It excludes live hardware, UI, and transcription.

| 15-minute audio trial | FLAC history | AAC history |
| --- | ---: | ---: |
| Capture CPU | 0.076% (0.0756–0.0783) | 0.635% (0.628–0.638) |
| Additional process footprint | 98.4 MB (98.3–98.7) | 27.0 MB (26.95–26.97) |
| Rolling disk reads and writes after warm-up | 0 measured | 0 measured |
| Save time | 6.26 s (6.25–6.35) | 11.6 ms (10.7–12.0) |
| Saved M4A | 21.06 MB | 21.11 MB |

AAC continuously encodes and can reuse packets. FLAC preserves 16-bit PCM and postpones AAC encoding until save. PCM uses about 259 MB of raw payload per 15 minutes. The two-minute PCM trial took 0.74 s to save. Larger AAC input batches had a modest CPU benefit in the short test, insufficient to justify extra buffering.

A time-aligned 60-second comparison of the two exported AAC files against the synthetic source gave microphone/left/right SNR of 35.20/33.38/33.55 dB via FLAC and 35.25/33.49/33.57 dB via AAC. This checks signal error on one fixture. It does not establish perceptual equivalence. Measure battery separately. Mixed-mode saves, stereo copies, and video have different costs.

### Screen evidence on Apple M2

Five trials per format at 1080p and 15 fps. Six-second synthetic static and scrolling text sequences used H.264 at a 3 Mbps target and HEVC at 1.5 Mbps. The long test assembled 180 repeated five-second segments with AAC audio and verified both tracks. These are comparisons of the tested settings, with different target bitrates.

| Metric | H.264 | HEVC |
| --- | ---: | ---: |
| Test process CPU, one core | 3.41% (3.15–6.43) | 3.54% (3.31–5.44) |
| Sampled peak footprint increase | 19.1 MB (19.0–27.4) | 22.4 MB (19.0–27.5) |
| Rolling file growth, derived from segment bytes | 565 kB/s | 377 kB/s |
| 15-minute MOV with audio | 495.8 MB | 329.2 MB |
| 15-minute save | 1.13 s (1.02–1.61) | 0.92 s (0.58–1.33) |
| Static / scrolling luma SSIM, higher is closer to source | 0.9954 / 0.9993 | 0.9918 / 0.9988 |

HEVC reduced file size by about 34% on this workload. Timing, CPU, and footprint ranges overlap. File growth differs from physical disk writes. Short segments can exceed the bitrate target. Long exports reused cached media, so measure real desktop sessions before promising rates or battery savings. Count the separate M4A when estimating total saved storage.

### Search and speech evidence

Read [the native search results and asset instructions](SEARCH-FEASIBILITY.md) and [the ranking fixtures](Tests/SemanticRankingFixtures.json). At the app's tested 0.35 cutoff, quantized MiniLM found 16/20 paraphrases and 4/4 close alternatives. It correctly returned nothing on 8/10 absent queries. The 2 ms warm p95 covered cached vector scoring. A cold two-passage UI test took about 520 ms. Measure first useful result and time to playback separately on a realistic library.

The [speech accuracy study](research/speech-accuracy-2026-11-04.md), [local Whisper comparison](research/whisper-local-models-2026-11-04.md), and [quiet speech notes](research/whispered-speech-2026-11-04.md) provide prior work. Third-party accuracy figures do not establish quality on Replay's separated channels. Use matched, consented samples with verified transcripts before changing engines.

## Verification and delivery

From the repository root on macOS with the Xcode command-line tools and the project's SwiftPM dependencies available, run the following checks.

```sh
git status --short
git rev-parse --short HEAD
swift build --disable-sandbox -c release
bash Scripts/check.sh
git diff --check
```

- [Scripts/check.sh](Scripts/check.sh) compiles standalone checks. Add new deterministic tests to its appropriate loop. A successful SwiftPM build alone does not exercise these checks. Confirm screen tests have an isolated temporary directory. The HEVC-only change was checked with focused sync, recovery, and integration tests. Rerun the full suite before treating the baseline as green.
- For ranking work, run `python3 Scripts/benchmark-semantic.py` with the documented local dependencies. Test exact-only and bundled semantic builds. Follow [asset preparation](SEARCH-FEASIBILITY.md#prepare-the-macos-model-assets) when needed.
- For new performance claims, create a repeatable harness using [PipelineBenchmark](Tests/PipelineBenchmark.swift), [HybridLongCheck](Tests/HybridLongCheck.swift), and [ScreenReplayCheck](Tests/ScreenReplayCheck.swift) as starting points. Generate the three-channel input for HybridLongCheck with [fixture.sh](Tests/FLACBufferPrototype/fixture.sh) using macOS say and FFmpeg. The December comparison harnesses were temporary. The existing checks do not reproduce every table above.
- Use release builds and identical generated inputs. Alternate at least five trials per variant. Report failures, median, range, machine, OS, power mode, and run length. Log CPU seconds, memory footprint, disk counters, output bytes, and time to playable media separately. Validate decoded duration, channel identity, sync markers, and caption offsets. Include one real-time soak through retention rollover.
- Live checks can capture private audio or screen content. Use an authorized test session with synthetic media. [Scripts/live-sync-check.sh](Scripts/live-sync-check.sh) exercises live audio. [ScreenReplayLiveCheck](Tests/ScreenReplayLiveCheck.swift) and [DeviceChangeLiveCheck](Tests/DeviceChangeLiveCheck.swift) require separate runs. Cover sleep/wake, device changes, explicit Stop Sharing, revoked permission, and low disk in a controlled environment.
- For an authorized installation, build with `bash Replay/build.sh`. Verify with `codesign --verify --deep --strict --verbose=2 build/Replay.app`. Confirm the original signing identity and optional semantic assets before replacing the app. Keep a rollback copy. Restarting clears unsaved history. Verify the installed bundle, launch, and actual recording behavior before reporting success.
- Hand back the commit, affected flows, test results, before/after evidence, remaining risks, and installation status. Never commit private clips, transcript contents, scratch assets, credentials, or machine-specific paths.
