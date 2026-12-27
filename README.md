# Timefold

A local macOS menu-bar audio replay app, adapted from [CallTape](https://github.com/backpropghost/calltape) (source revision `bd883c2`). The included PolyForm Noncommercial license applies; commercial use requires permission. See LICENSE.

The app captures system output and the microphone, keeps a rolling local buffer, and saves a selected trailing interval as an AAC-encoded `.m4a` file. The menu provides 30-second and multi-minute quick saves. A configurable global shortcut saves the selected duration; the default is Control–Option–R. The Clips window lets you rename clips, reveal them in Finder, move them to Trash, and save a separate stereo copy. Audio clips use one three-channel AAC track: stereo system audio in left/right and microphone in the center. Editors can extract the channels separately. Apple's playback mixer includes all three channels on stereo output. Other players and conversion tools may require explicit downmixing and may otherwise omit the center channel. Saved clips are in `~/Music/Timefold Clips`.

macOS 15 or later is required. The app needs Microphone and System Audio Recording access. On first start select Start and grant permissions. Open at login is configurable. The microphone is captured independently of a call's mute control.

Open **Latest clip** to review a save. Filter clips across the top and select one on the left. Click the waveform or a transcript sentence to seek. Scroll to read ahead, then turn on **Follow playback** to return to the current sentence. If screen recording started late, the player shows **Audio only** until the video begins. Screen-only saves play as silent movies.

Choose **Trim** beside the playback controls to save part of a clip. Drag the blue handles or enter start and end times in minutes and seconds (for example, `1:14.250`). Press Play to preview the selection, then **Save a copy**. The original stays in the library. Trimming starts with the whole clip, or up to 30 seconds around a search match when inspecting a passage. A copy includes only the screen coverage within the selection and drops transcript words that cross a cut.

Press Control–Shift–Space or choose **Search clips** in the menu to search saved transcripts. Use the arrow keys to choose a result, Return to play from its timestamp, and Escape to close. Press Command–Return to inspect the passage paused in the library. Escape returns focus to the same search and selection. Use the arrows and Return to inspect another match. You can change or disable the search shortcut in Settings. Builds with the MiniLM model installed also find related transcript passages on-device. Exact matches come first. Turn off **Search by meaning** in Settings to use exact matches alone.

Transcribed clips can show a descriptive title in the library and search. Timefold uses Apple's on-device model when available and a transcript excerpt otherwise. Choose **Edit title** to set your own title. The audio and screen filenames stay the same.

Timefold prefers a private Core Audio aggregate that synchronizes the system tap and microphone on one device clock. When that setup is unavailable or fails, it falls back to independently captured inputs and shows a compatibility-timing warning; long-term alignment on that fallback is not guaranteed.

Timefold offers three in-memory rolling buffer modes. FLAC is the default and preserves 16-bit audio losslessly while using less CPU than continuous AAC in our tests. PCM avoids continuous compression but uses about 259 MB for 15 minutes or 1.04 GB for one hour, before overhead. AAC uses much less memory and saves quickly. FLAC memory use varies with the audio and can approach PCM in a noisy worst case. Switching modes preserves existing history. Clips remain AAC M4A; saving FLAC or PCM history requires encoding, so long clips can take longer to save. Clips spanning an AAC mode switch re-encode that earlier AAC portion.

Pausing, quitting, sleep, or a crash discards unsaved history; saved clips remain. RAM buffering avoids intentional rolling-audio files but macOS may swap memory; it is not guaranteed secure erasure. Sleep attempts to restart capture on wake. After a capture interruption, Timefold preserves buffered history and attempts to reconnect. Short missing intervals are represented by silence and flagged in the menu. If recovery is not possible, history remains available to save; manually discarding it starts a fresh buffer. When upgrading, save any wanted history before quitting the old version. Earlier releases kept temporary audio on disk; the app removes that old buffer on launch.

## Build

Run `Replay/build.sh` with Xcode command-line tools. It signs `build/Timefold.app` with your local Apple Development certificate. If several are available, set `TIMEFOLD_SIGN_IDENTITY` to the desired certificate fingerprint before building. Login launch may require installing the app in Applications and approval in System Settings.

If `build/SemanticAssets` contains the prepared MiniLM assets, the build includes local semantic search. See [the model notes](SEARCH-FEASIBILITY.md) for the benchmark and asset preparation.

Run `Scripts/check.sh` to run the synthetic checks. Set `TIMEFOLD_TEST_SEMANTIC_ASSETS` to the prepared asset directory to exercise the MiniLM path in the overlay test. The AAC tests require access to macOS audio services and may fail inside a restricted shell sandbox. `Scripts/live-sync-check.sh` performs an explicit 12-second device test and deletes its temporary clip; set `TIMEFOLD_LIVE_SECONDS` to run up to one hour. The live check captures the current microphone and system audio locally.

## Verification status

Automated checks cover bounded queues, channel separation, packet-preserving AAC export, lossless block retention, mode switching, synthetic synchronization and clock drift. They do not replace on-device tests for microphone and system capture, Bluetooth, device changes, sleep/wake, long-term synchronization or performance. The AAC encoder and queues can introduce a short delay at the live edge.

Timefold includes libFLAC 1.5.0 under its BSD-style license; the license is bundled with the application.
