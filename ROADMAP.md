# Timefold roadmap

> **Historical plan.** Use the [six-phase implementation handoff](AGENT-HANDOFF.md) for current priorities, shipped behavior, and acceptance tests. The November experiments below remain useful background.

Updated 20 November 2026. This is a proposed delivery plan, not an implementation report.

Timefold should let you recover a moment you remember without requiring you to remember when it happened. Keep the menu-bar app small, recording inexpensive, and processing local. The next addition is a keyboard search overlay with timestamped results. Screen-text search, useful names, and optional three-hour history follow.

## Current foundation

- Audio uses the existing microphone and system-audio capture path, including FaceTime. Screen replay must continue to use that audio.
- FLAC, PCM, and AAC rolling audio modes exist. FLAC is the default. Audio history is in memory, while screen history is on disk.
- Saved clips already have automatic Apple transcription, separate source labels, fine text timings, captions, and literal transcript search.
- `TranscriptSearch.matching` finds text in saved transcript segments. It does not search by meaning or search unsaved history. `ClipLibrary.refresh` loads all saved transcript documents into memory.
- Audio retention, quick-save duration, AAC packet capacity, and screen retention have one-hour limits in several modules. `TranscriptAudio.samples` rejects input over 3,700 seconds and materializes a whole source as Float samples.
- The 15-minute live export stayed within one video frame for the seven visible test markers. The reliability results below record the workload and coverage limits.

## Product order

| Priority | Addition | What you can do | Background cost |
| --- | --- | --- | --- |
| 1 | Shortcut search overlay | Type words or a sentence, inspect a match, jump to its timestamp | Saved-clip indexing only at first |
| 2 | Search by meaning | Find “when we postponed the launch” even if those exact words were not said | Embed new text once; search on demand |
| 3 | Useful clip names | Recognize clips by topic instead of timestamp alone | Generate after save; unload when idle |
| 4 | Search recent unsaved history | Find and save something you forgot to clip | Optional ongoing speech recognition; benchmark before enabling |
| 5 | Search screen text | Find a slide, error message, or page by its visible words | Sampled OCR with deduplication |
| 6 | Up to three-hour history and saves | Recover a longer discussion or session | Optional disk-backed audio; more disk space |
| Later | Visual-event search | Find non-text events such as a diagram or gesture | Separate image-model experiment |
| Later | Save a complete thought | Include context before a match and optional post-roll | Small extra retention and delayed finalization |

No full editor, continuous general-purpose AI agent, or cloud requirement is proposed. Three-hour storage can proceed independently of search after the reliability work.

## Search experience and feasibility

Open a compact native panel with a configurable shortcut. Type a sentence. Each result shows the actual matching passage, source, clip name, and timestamp. Arrow keys select a result, Return opens at the moment, and Escape dismisses the panel. Provide a clear Saved clips or Recent history scope. Do not show an invented conversational answer in place of evidence.

The first release searches saved clips. Add semantic ranking before describing it as sentence-meaning search. Later, recent-history matches can be saved with a short context margin. Pin the selected media range during export so rolling eviction cannot remove it. Existing audio playback can seek directly. Video seeking through an external player needs a verified player integration or an exported excerpt starting at the match; opening a movie file alone does not establish timestamp seeking.

The native components are available:

- SpeechAnalyzer supports streaming transcription and timed results. Existing saved-clip transcription can populate the first index without new continuous processing. [Apple SpeechAnalyzer](https://developer.apple.com/videos/play/wwdc2025/277/)
- SQLite FTS5 supports ranked text search and snippets. It does not provide semantic matching by itself. [SQLite FTS5](https://www.sqlite.org/fts5.html)
- NaturalLanguage sentence embeddings support a local semantic prototype. Keep exact matches alongside semantic candidates. [Apple NLEmbedding](https://developer.apple.com/documentation/naturallanguage/nlembedding)
- Vision recognizes text in images. OCR finds visible words but does not explain visual events. [Apple Vision](https://developer.apple.com/documentation/vision/recognizetextrequest)
- Foundation Models can supply optional transcript-based titles. Newer Apple APIs also describe on-device image input and Spotlight-based retrieval. Those capabilities need their own SDK and runtime checks, not assumptions based on the app's macOS 26 baseline. [Apple Foundation Models updates](https://developer.apple.com/videos/play/wwdc2026/241/)

Local smoke checks on this Mac succeeded for SQLite FTS5 and English sentence embeddings. With the synthetic query “When did we decide to delay the release?”, the native 512-dimensional embedding ranked “We agreed to postpone the launch until next month.” first among four candidates. Cosine scores were 0.617 for that paraphrase, 0.520 for a contradictory launch statement, 0.500 for release-note text, and 0.154 for weather. These are similarity scores, not probabilities or an accuracy benchmark. They establish API feasibility, not production retrieval quality. No private recordings were used.

The machine reports macOS 27.0, but the selected SDK reports 26.1. New image-input APIs require a toolchain availability check. They are unnecessary for the first search release. See [the research notes](SEARCH-FEASIBILITY.md) for platform constraints and Screenpipe's related approach.

## Proposed data and processing design

Store a `Moment` with a stable recording ID, capture-session ID, source, start and end media time, text, and retention class. Saved clips retain their own IDs across rename. Search results reference those IDs rather than filenames. Word timings stay attached to their original audio timeline. Generated names and embeddings never determine timestamps.

Use a private SQLite index for saved content and a separate expiring index for unsaved content. Index finalized transcript spans rather than entire recordings. A small serial worker owns index writes and model access. Start with FTS5 plus a bounded vector scan. Add an approximate-neighbor library only if measured index size requires it.

For recent history, send audio from the existing writer pipeline into a bounded analysis queue, never from an inference call inside the real-time callback. Convert each source into a supported SpeechAnalyzer format. Preserve original media time through resampling and gaps. Display indexing lag and skip or backfill analysis when overloaded; recording takes priority. Microphone and computer audio are sources, not automatically identified people.

Sample changed screen frames for OCR. Reuse captured frames or existing video segments, avoid a second screen recorder, and do not retain pixel buffers indefinitely. Store the observed interval and text, then deduplicate identical screens. Sampled OCR can miss briefly visible text. Retention, pause, exclusions, and forgetting history must also affect transcripts, thumbnails, embeddings, OCR, and database journals.

Prefer an app-private index over Spotlight for unsaved history initially. Spotlight integration could be useful for saved clips, but broad system indexing and expiry behavior need evaluation first. A language model is optional enrichment, never a dependency of saving or finding exact words.

## Three-hour storage proposal

Separate the retention limit from the selected save duration. Raising the limit should not silently switch the user's codec or storage policy. Keep today's short in-memory mode. Offer an explicit long-history mode that writes completed audio segments to a private disk cache, with bounded working memory and automatic eviction. Compare disk-backed FLAC with AAC before choosing the default for that mode.

Calculated payload sizes at current settings, in decimal GB, excluding containers, indexes, and temporary exports:

| Representation | One hour | Three hours | Qualification |
| --- | ---: | ---: | --- |
| PCM, 48 kHz × 3 channels × 16 bits | 1.037 GB | 3.110 GB | Exact raw payload arithmetic |
| AAC, 192 kb/s | 0.086 GB | 0.259 GB | Configured-rate estimate |
| H.264 video, 3 Mb/s | 1.350 GB | 4.050 GB | Average bitrate target, not a hard cap |
| FLAC | Content dependent | Content dependent | Do not promise speech compression ratios for noise |

Video plus AAC is approximately 4.31 GB for three hours at those target rates. A save needs room for output while source segments remain pinned. FLAC saves also encode AAC. Treat free-disk checks, temporary-output limits, cancellation, and cleanup as release requirements.

Stream transcription and export in bounded chunks. Simply removing the current duration guard would allocate about 691 MB of Float32 samples for one three-hour source at 16 kHz, before model memory or other sources. Long exports must preserve AAC priming, mixed-mode history, audio/video timing, and caption offsets across segment boundaries.

## Delivery plan

The IDs below are proposed implementation units, not created pull requests. Land P1, then P2. P3 and P7 can branch after P2. P4, P5, and P6 build on P3. Their changes to shared indexing code should land sequentially. P8 waits for P6. Every changed interaction requires user review before release.

### P1. Establish trustworthy synchronization evidence

- [ ] Dependencies: current working recorder only.
- [ ] Files: `Tests/ScreenReplayCheck.swift`, `Tests/ScreenReplayLiveCheck.swift`; change `ScreenReplay.swift`, `CaptureEngine.swift`, or `ClockDriftCorrector.swift` only if evidence identifies a defect.
- [ ] Verify the synthetic marker detector against decoded frame presentation timestamps and known audio sample positions. Do not infer displayed-frame onset from nearest-image seeking.
- [ ] Run automated flashes and audio clicks across rotation, save boundaries, static screens, sleep/wake, and 15-minute capture. Extend to three hours in P7.
- [ ] Unit evidence: known skew and zero-skew fixtures produce the expected result.
- [ ] Live evidence: export markers at the beginning, middle, and end. Report constant error separately from drift. Proposed gate: no growing drift, with absolute marker skew within one 15 fps frame plus 20 ms measurement tolerance.
- [ ] Performance evidence: compare recording CPU time and dropped frames against the same baseline stimulus. No sustained extra work when diagnostics are disabled.

### P2. Finish reliability and status polish

- [ ] Depends on P1. Files: `ReplayModel.swift`, `AudioReplay.swift`, `ClipLibrary.swift`, `ClipOperations.swift`, and focused existing tests.
- [ ] Show actual readiness for microphone, system audio, and optional video. Distinguish requested settings from active capture. Show the available duration when history is shorter than requested.
- [ ] Make save, transcription, and caption failure states actionable. Preserve usable saved audio if a later video or caption step fails. Keep existing recovery behavior; test it before adding replacement machinery.
- [ ] Audit restart, failed export cleanup, queue resumption, rename/trash sidecars, and sleep/device changes. Avoid new recurring UI polling.
- [ ] Unit evidence: state transitions and sidecar operations preserve the right files and preferences.
- [ ] Live evidence: interrupt work, relaunch, reconnect an audio device, and save while recording continues. No false “Recording” state for a failed required source.
- [ ] Performance evidence: compare matched 10-minute runs. Investigate increases above 0.5 percentage points of one-core CPU or 10 MB steady memory before accepting. These are proposed regression thresholds, not existing measurements.

#### Reliability verification, 20 November 2026

- The release build and `Scripts/check.sh` passed. The synthetic export check now reads decoded frame timestamps and puts the rotation boundary at a known time. It measured 66.7 ms at the boundary and 266.7 ms when the test injected an additional 200 ms of audio lead.
- The 15-minute FLAC and screen replay test matched seven of eight tones to visible flashes. Video followed audio by 1.7 to 51.7 ms, with a median of 18.3 ms and no consistent growth across the matched markers. At the unmatched tone, the export still had 15 video frames within the surrounding second, but the test window was absent from its expected position. A separate 60-second export measured 23.3 ms.
- The 15-minute movie saved in 8.30 seconds. Recording used 1.96% of one CPU core on average, reached 74.2 MiB peak process RSS, and used 199.55 MB of temporary video storage. In one matched 60-second pair, audio alone used 0.89% of one core and 28.8 MiB peak RSS. Audio and screen used 3.07% and 54.6 MiB, with 12.51 MB of temporary video. This is a single comparison on one Mac.
- An injected device event exercised hardware reconnection and preserved audio. All 12 hardware capture lifecycle iterations passed. Injected sleep and wake notifications restarted capture and verified a new save. Physical sleep, physical device swaps, and revoking system permissions were outside this run.
- The shortcut handler saved a fixture, VLC loaded and rendered the generated SRT in a headless software playback test, and rename and Trash kept the five clip files together. The integration check verifies subtitle timing after a 400 ms trim. Failed screen saves preserved playable audio, and an Apple transcription write failure could be retried successfully.

### P3. Add the saved-moment search overlay

- [ ] Depends on P2. Files: new `MomentIndex.swift` and `SearchOverlay.swift`; `GlobalShortcut.swift`, `ClipLibrary.swift`, `ClipLibraryView.swift`, and `Transcription.swift` integration.
- [ ] Index existing saved transcripts incrementally. Use stable clip identities and fine timing when available. Preserve playback and avoid loading all transcript text into the UI on every refresh.
- [ ] Add the keyboard panel, result snippets, source labels, and seek-to-match behavior. Treat the query as text rather than unescaped FTS syntax.
- [ ] Compare native embeddings and lexical ranking on a labeled set of at least 50 exact, paraphrase, contradictory, absent, and multi-source queries. Do not call lexical-only retrieval semantic search.
- [ ] Unit evidence: index rebuild, rename, deletion, phrase spanning, Unicode queries, and correct timestamp resolution.
- [ ] Live evidence: open from another app, search, select, and hear the target passage. Escape restores focus. Verify external video behavior explicitly.
- [ ] Performance evidence: compare current recording baseline with the panel closed. Proposed gates: no recurring closed-panel work; warm query p95 under 200 ms on 10,000 spans; at least 90% top-three recall on the agreed labeled set, reported separately by query category. Report cold model latency separately.
- [ ] User review: approve the shortcut and compact panel interaction before release.

### P4. Generate useful names after save

- [ ] Depends on P3. Files: new `ClipNaming.swift`; `ClipLibrary.swift` and clip metadata/index integration.
- [ ] Generate a short editable display title from the transcript. Keep filenames stable initially to avoid renaming races. Never overwrite a user-edited title. Fall back to a transcript excerpt and date when the model is unavailable.
- [ ] Unit evidence: empty transcript, unavailable model, duplicate titles, cancellation, and user edits win over late generation.
- [ ] Live evidence: save speech and silence clips, then verify names identify their contents without invented people or decisions.
- [ ] Performance evidence: measure cold/warm latency and peak memory separately; generation must not block recording or Save. No persistent generation task after completion.

### P5. Make recent unsaved speech searchable

- [ ] Depends on P3 and P1's timeline evidence. Files: new `LiveTranscriptIndexer.swift`; capture-writer integration, `MomentIndex.swift`, `ReplayModel.swift`, and the search panel.
- [ ] Prototype one versus two analysis streams and continuous versus short-batch recognition. Preserve source labels and quiet speech. Do not enable aggressive silence gating without a whisper-recall test.
- [ ] Add explicit opt-in, bounded backlog, expiry, indexing status, and snapshot pinning when saving a result. Background recognition is not free.
- [ ] Unit evidence: finalized-result replacement, discontinuities, expired hits, cancellation, and transcript/media deletion agree.
- [ ] Live evidence: speak a phrase, search without saving first, and save the matching passage while capture continues. Repeat with microphone and computer audio.
- [ ] Performance evidence: matched silence, speech, music, and overlap runs. Report incremental CPU, memory, inference latency, and backlog. Provisional stop gates: over 3 additional one-core CPU percentage points during speech, over 250 MB extra steady memory, or p95 finalized-text lag over 10 seconds. Revisit these product budgets with the user if native recognition cannot meet them.

### P6. Search screen text

- [ ] Depends on P3. Files: new `ScreenTextIndexer.swift`; `ScreenReplay.swift`, `MomentIndex.swift`, and search result rendering.
- [ ] Start with saved videos, then offer sampled recent-screen indexing. Compare one-frame-per-second and change-triggered sampling with a maximum rate. Reuse the original video timestamps.
- [ ] Unit evidence: duplicate screens, OCR time mapping, eviction, and exclusions.
- [ ] Live evidence: find a known slide title and an error message, then open the correct moment. Report missed brief text rather than claiming complete coverage.
- [ ] Performance evidence: measure OCR recall, CPU, memory, and video dropouts with the same content. Provisional recent-screen budget: under 2 extra one-core CPU percentage points on a static desktop and no unbounded frame queue. Keep OCR optional if it exceeds the budget.

### P7. Support three-hour history and clips

- [ ] Depends on P2. Files: `HybridBuffer.swift`, `LosslessBuffer.swift`, `SegmentStore.swift`, `ScreenReplay.swift`, `ReplayModel.swift`, `Transcription.swift`, and the save UI. Introduce a shared retention policy instead of changing scattered constants independently.
- [ ] Compare disk-backed FLAC and AAC under speech and noisy audio. Keep disk-cache eviction independent of active export references. Bound export concurrency and cache growth.
- [ ] Stream long transcription input. Preserve source separation and ensure captions remain aligned through long exports.
- [ ] Unit evidence: 180-minute bounds, eviction while saving, mode switches, low disk, interrupted outputs, and retention changes.
- [ ] Live evidence: actual three-hour soak with periodic markers and exports at 15, 60, and 180 minutes. Verify the first and last samples, frame timing, and subtitles.
- [ ] Performance evidence: report sustained CPU, memory plateau, disk write rate, cache size, save latency, and peak space during exports. Fail on unbounded memory growth or unexplained audio/video drift. Target no more than 50 MB steady working-memory growth between 15 and 180 minutes in disk mode, excluding OS file cache and separately reported export peaks.
- [ ] User decision before implementation: disk-mode codec default, disk budget, and what happens when space runs low. Do not silently shorten promised history or change codecs.

### P8. Evaluate visual-event search

- [ ] Depends on P6. Use supported on-device image input or a local image-text retrieval model on sampled saved frames first.
- [ ] Test diagram and non-text event queries separately from OCR. A single-frame description cannot establish a multi-frame action.
- [ ] Measure retrieval quality, model availability, cold latency, and memory before proposing continuous indexing. Stop if costs conflict with the background-recording goal.

## Decisions and evidence still needed

No search accuracy, continuous-ASR cost, OCR cost, or three-hour save performance is established yet. The smoke check is deliberately small. The rollout order follows the pstack principle “Sequence work into verifiable units”: prove timestamp navigation on saved media before adding live inference or longer retention.

Before implementation, confirm the overlay shortcut and review its interaction. Confirm disk policy before P7. Keep signing changes outside this roadmap as requested. Do not introduce cloud inference, broader accessibility capture, or continuous visual understanding as hidden dependencies.
