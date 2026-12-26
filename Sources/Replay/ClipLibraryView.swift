import SwiftUI
import AppKit

private func clipTime(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded(.down)))
    return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
}
struct ClipLibraryView: View {
    @ObservedObject var library: ClipLibrary
    @State private var renaming: SavedClip?
    @State private var renameText = ""
    @State private var renamingFiles = false
    @State private var deleting: SavedClip?
    @State private var showingTranscript = false
    @State private var engine: TranscriptEngine = .apple
    @State private var isScrubbing = false
    @State private var scrubPosition: Double = 0
    var body: some View {
        let filteredClips = self.filteredClips
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) { Text("Your Clips").font(.title2.weight(.semibold)); Text("Saved moments, ready when you need them.").font(.subheadline).foregroundStyle(.secondary) }
                Spacer()
                Button { library.openFolder() } label: { Label("Open Folder", systemImage: "folder") }
            }.padding(20)
            HStack { Image(systemName: "magnifyingglass").foregroundStyle(.secondary); TextField("Search clips and transcripts", text: $library.searchText).textFieldStyle(.plain); if !library.searchText.isEmpty { Button { library.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) } }.padding(.horizontal, 20).padding(.bottom, 12)
            Divider()
            if library.clips.isEmpty {
                Spacer()
                VStack(spacing: 10) { Image(systemName: "waveform").font(.system(size: 32)).foregroundStyle(.secondary); Text("No clips yet").font(.headline); Text("Save a moment from the Timefold menu.").font(.subheadline).foregroundStyle(.secondary) }.frame(maxWidth: .infinity)
                Spacer()
            } else if filteredClips.isEmpty {
                Spacer()
                VStack(spacing: 8) { Image(systemName: "magnifyingglass").font(.title2); Text("No matching clips").font(.headline); Text("Search clip names and saved transcripts.").font(.caption) }.foregroundStyle(.secondary).frame(maxWidth: .infinity)
                Spacer()
            } else {
                HStack(spacing: 0) {
                    List(selection: $library.selected) {
                        ForEach(filteredClips) { clip in
                            HStack(spacing: 11) {
                                Button { library.togglePlayback(clip) } label: { Image(systemName: library.playing == clip.url ? "pause.circle.fill" : "play.circle.fill").font(.title2).foregroundStyle(Color.accentColor) }.buttonStyle(.plain).help(library.playing == clip.url ? "Pause" : "Play")
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(clip.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                    if library.transcribing.contains(clip.url) || library.transcriptionQueue.contains(clip.url) { Text("Transcribing…").font(.caption).foregroundStyle(.secondary) }
                                    else if let hit = hits(clip).first {
                                        Button { library.selected = clip.url; library.seek(clip, to: hit.start); library.showTranscript(clip); showingTranscript = true } label: { Text(hit.text).font(.caption).foregroundStyle(.secondary).lineLimit(2) }.buttonStyle(.plain)
                                    }
                                    else { Text(clip.date, style: .date).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer(); Text(clipTime(clip.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }.padding(.vertical, 5).tag(clip.url)
                        }
                    }.listStyle(.inset).frame(minWidth: 280)
                    Divider()
                    if let selected = library.selected, let clip = library.clips.first(where: { $0.url == selected }) { ScrollView { details(clip).frame(maxWidth: .infinity, alignment: .leading) }.frame(minWidth: 220, maxWidth: 255, maxHeight: .infinity, alignment: .topLeading) }
                    else { VStack(spacing: 8) { Image(systemName: "cursorarrow.click").font(.title2); Text("Select a clip").font(.subheadline) }.foregroundStyle(.secondary).frame(minWidth: 220, maxWidth: 255, maxHeight: .infinity) }
                }
            }
            Divider()
            HStack {
                if let error = library.error { Text(error).foregroundStyle(.secondary); Button("Dismiss") { library.error = nil } }
                else if let message = library.message { Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                else { Text("Stereo copies leave the original clip unchanged.").foregroundStyle(.secondary) }
                Spacer()
            }.font(.caption).padding(.horizontal, 20).padding(.vertical, 11)
        }
        .sheet(isPresented: $showingTranscript) {
            if let url = library.transcriptClip, let clip = library.clips.first(where: { $0.url == url }) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack { Text("Transcript").font(.title2.weight(.semibold)); Spacer(); Button("Done") { showingTranscript = false } }
                    HStack { Picker("Engine", selection: $engine) { ForEach(TranscriptEngine.allCases) { Text($0.rawValue).tag($0) } }.frame(width: 180).disabled(library.transcribing.contains(clip.url))
                        Button(library.transcript == nil ? "Transcribe" : "Transcribe again") { library.transcribe(clip, using: engine) }.disabled(library.transcribing.contains(clip.url))
                        if library.transcribing.contains(clip.url), let status = library.transcriptStatus[clip.url] { ProgressView().controlSize(.small); Text(status).font(.caption); Button("Cancel") { library.cancelTranscription() } }
                        if library.transcript != nil { Button("Copy") { library.copyTranscript() } }
                        Spacer()
                    }
                    if let error = library.clipErrors[clip.url] { Text(error.message).font(.caption).foregroundStyle(.secondary) }
                    if engine == .parakeet && library.transcript == nil { Text("Parakeet downloads a speech model the first time. Audio stays on your Mac.").font(.caption).foregroundStyle(.secondary) }
                    if let transcript = library.transcript {
                        ScrollView { LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(transcript.segments) { segment in
                                Button { library.seek(clip, to: segment.start) } label: {
                                    HStack(alignment: .top) { Text(clipTime(segment.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 50, alignment: .leading)
                                        VStack(alignment: .leading, spacing: 2) { Text(segment.source).font(.caption.weight(.semibold)).foregroundStyle(.secondary); Text(segment.text).textSelection(.enabled) }
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }.buttonStyle(.plain)
                            }
                        }.padding(.vertical, 8) }
                        Text("Transcribed with \(transcript.engine). Select a timestamp to move playback.").font(.caption).foregroundStyle(.secondary)
                    } else { Spacer(); Text("Transcribe this clip on your Mac.").foregroundStyle(.secondary); Spacer() }
                }.padding(20).frame(minWidth: 540, minHeight: 400)
            }
        }
        .onAppear { library.refresh() }
        .onChange(of: library.selected) { _, _ in isScrubbing = false }
        .onChange(of: library.searchText) { _, _ in
            if let selected = library.selected, !filteredClips.contains(where: { $0.url == selected }) { library.selected = filteredClips.first?.url }
        }
        .alert(renamingFiles ? "Rename files" : "Edit clip title", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(renamingFiles ? "File name" : "Clip title", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Save") {
                if let clip = renaming {
                    if renamingFiles { library.rename(clip, to: renameText) }
                    else { library.editTitle(clip, to: renameText) }
                }
                renaming = nil
            }.disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Move clip to Trash?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Move to Trash", role: .destructive) { if let clip = deleting { library.trash(clip) }; deleting = nil }
        } message: { Text("You can recover it from the Trash.") }

    }
    private func hits(_ clip: SavedClip) -> [TranscriptSegment] {
        guard let document = library.transcriptIndex[clip.url] else { return [] }
        return TranscriptSearch.matching(document, query: library.searchText)
    }
    private var filteredClips: [SavedClip] {
        let term = library.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return library.clips }
        let key = TranscriptSearch.searchKey(term)
        return library.clips.filter { clip in
            if clip.title.localizedStandardContains(term) { return true }
            if let key, let grams = library.exactSearchIndex[clip.url], !grams.contains(key) { return false }
            return !hits(clip).isEmpty
        }
    }
    private func details(_ clip: SavedClip) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: clip.screenOnly ? "play.rectangle" : "waveform.circle.fill").font(.system(size: 38)).foregroundStyle(Color.accentColor)
            Text(clip.title).font(.headline).lineLimit(2).textSelection(.enabled)
            if let error = library.clipErrors[clip.url] {
                Text(error.message).font(.caption).foregroundStyle(.secondary)
                switch error.retry {
                case .playback(let time):
                    Button("Retry playback") {
                        if let time { library.playMoment(clip, at: time) } else { library.togglePlayback(clip) }
                    }
                case .transcription(let engine):
                    Button("Retry transcription") { library.transcribe(clip, using: engine) }
                case .stereo(let quality):
                    Button("Retry stereo copy") { library.makeStereoCopy(clip, quality: quality) }
                }
                Button("Dismiss") { library.clipErrors[clip.url] = nil }
            }
            if library.stereoExports.contains(clip.url) { Text("Saving stereo copy…").font(.caption).foregroundStyle(.secondary) }
            Text(ByteCountFormatter.string(fromByteCount: clip.bytes, countStyle: .file)).font(.caption).foregroundStyle(.secondary)
            if clip.screenOnly {
                Button { library.togglePlayback(clip) } label: { Label("Open silent screen clip", systemImage: "play.rectangle") }
            } else {
                audioActions(clip)
            }
            Button {
                renamingFiles = false
                renameText = clip.displayTitle ?? (ClipTitles.hasDefaultFilename(clip.url) ? "" : clip.title)
                renaming = clip
            } label: { Label("Edit title…", systemImage: "pencil") }
            .contextMenu {
                Button("Rename files…") {
                    renamingFiles = true
                    renameText = clip.url.deletingPathExtension().lastPathComponent
                    renaming = clip
                }.disabled(library.transcribing.contains(clip.url) || library.stereoExports.contains(clip.url) || library.screenExports.contains(clip.url))
            }
            Button { library.reveal(clip) } label: { Label("Show in Finder", systemImage: "folder") }
            Spacer()
            Button(role: .destructive) { deleting = clip } label: { Label("Move to Trash…", systemImage: "trash") }.disabled(library.transcribing.contains(clip.url) || library.stereoExports.contains(clip.url) || library.screenExports.contains(clip.url))
        }.buttonStyle(.plain).padding(20)
    }

    @ViewBuilder private func audioActions(_ clip: SavedClip) -> some View {
        VStack(spacing: 3) {
            Slider(value: Binding(
                get: { max(0, min(clip.duration, isScrubbing ? scrubPosition : (library.loaded == clip.url ? library.playbackPosition : 0))) },
                set: { value in if isScrubbing { scrubPosition = value } else { library.seek(clip, to: value) } }
            ), in: 0...max(0.01, clip.duration), onEditingChanged: { editing in
                if editing { scrubPosition = library.loaded == clip.url ? library.playbackPosition : 0; isScrubbing = true }
                else { let value = scrubPosition; isScrubbing = false; library.seek(clip, to: value) }
            }).disabled(clip.duration <= 0).accessibilityLabel("Playback position")
            HStack {
                Text(clipTime(isScrubbing ? scrubPosition : (library.loaded == clip.url ? library.playbackPosition : 0)))
                Spacer(); Text(clipTime(clip.duration))
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        Divider()
        if !hits(clip).isEmpty {
            Text("Matches").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(Array(hits(clip).prefix(20))) { hit in
                Button { library.seek(clip, to: hit.start); library.showTranscript(clip); showingTranscript = true } label: { VStack(alignment: .leading, spacing: 2) { Text(clipTime(hit.start)).font(.caption.monospacedDigit()).foregroundStyle(Color.accentColor); Text(hit.text).font(.caption).lineLimit(3) } }.buttonStyle(.plain)
            }
            Divider()
        }
        Button { library.togglePlayback(clip) } label: { Label(library.playing == clip.url ? "Pause" : "Play clip", systemImage: library.playing == clip.url ? "pause.fill" : "play.fill") }
        Button { library.showTranscript(clip); showingTranscript = true } label: { Label("Transcript…", systemImage: "text.bubble") }
        if library.screenExports.contains(clip.url) { Label("Saving screen clip…", systemImage: "hourglass").font(.caption).foregroundStyle(.secondary) }
        else if library.hasVideo(clip) {
            let preparing = library.transcribing.contains(clip.url) || library.transcriptionQueue.contains(clip.url)
            Button { library.openVideo(clip) } label: { Label("Open screen clip", systemImage: "play.rectangle") }.disabled(preparing)
            if preparing { Text("Preparing captions…").font(.caption).foregroundStyle(.secondary) }
            else if CaptionFiles.readTiming(for: clip.url) == nil { Text("Captions aren’t available for this older screen clip.").font(.caption).foregroundStyle(.secondary) }
            else if library.transcriptIndex[clip.url] == nil { Text("Transcribe this clip to add captions.").font(.caption).foregroundStyle(.secondary) }
        }
        Menu {
            Button("Standard · 192 kbps") { library.makeStereoCopy(clip) }
            Button("Compact · 96 kbps") { library.makeStereoCopy(clip, quality: .compact) }
        } label: { Label("Make stereo copy", systemImage: "speaker.wave.2") }.disabled(library.stereoExports.contains(clip.url))
    }
}
