import AVKit
import Combine
import SwiftUI
import AppKit

private func clipTime(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded(.down)))
    return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
}
final class ClipWindow: NSWindow {
    var handleSearchKey: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleSearchKey?(event) == true { return }
        super.sendEvent(event)
    }
}

struct ClipLibraryView: View {
    @ObservedObject var library: ClipLibrary
    @ObservedObject var moments: MomentSearch
    @State private var renaming: SavedClip?
    @State private var renameText = ""
    @State private var renamingFiles = false
    @State private var deleting: SavedClip?
    @FocusState private var searching: Bool

    var body: some View {
        let clips = library.clips.filter(library.filter.includes)
        let current = clips.first { $0.url == library.selected } ?? clips.first
        VStack(spacing: 0) {
            HStack {
                Button { library.openFolder() } label: { Label("Open Folder", systemImage: "folder") }
                    .labelStyle(.iconOnly).help("Open clips folder")
                Spacer()
                Picker("Filter", selection: $library.filter) {
                    ForEach(ClipFilter.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize().accessibilityLabel("Filter clips")
                Spacer()
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search clips", text: $library.searchText).textFieldStyle(.plain).focused($searching)
                    if !library.searchText.isEmpty {
                        Button { library.searchText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain).help("Clear search").accessibilityLabel("Clear search")
                    }
                }.padding(6).frame(maxWidth: 215).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            }.padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            if library.clips.isEmpty && library.refreshing {
                ProgressView("Loading clips…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if library.clips.isEmpty {
                ContentUnavailableView("No clips yet", systemImage: "waveform", description: Text("Save a moment from the Replay menu."))
            } else if let current {
                HSplitView {
                    if !moments.query.isEmpty {
                        momentList
                    } else {
                        List(selection: $library.selected) {
                            ForEach(clips) { clip in
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(clip.title).font(.headline).lineLimit(1)
                                        Text(clip.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                                        Text(clipTime(clip.duration) + " · " + (clip.screenOnly ? "Silent screen" : clip.hasScreen ? "Audio + screen" : "Audio only")).foregroundStyle(.secondary)
                                    }.font(.caption)
                                    Spacer()
                                    if library.playing == clip.url { Image(systemName: "speaker.wave.2.fill").accessibilityLabel("Playing") }
                                    else if clip.hasScreen { ClipThumbnail(clip: clip) }
                                }.padding(.vertical, 6).tag(clip.url).contextMenu { actions(clip) }
                            }
                        }.id(library.filter).listStyle(.sidebar).frame(minWidth: 260, idealWidth: 260, maxWidth: 300)
                    }
                    details(current).frame(minWidth: 490, maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
                }
            } else {
                ContentUnavailableView("No matching clips", systemImage: "magnifyingglass", description: Text("Change the filter or search terms."))
            }
            if library.error != nil || library.message != nil {
                HStack {
                    Text(library.error ?? library.message ?? "")
                    Spacer()
                    Button("Dismiss") { library.error = nil; library.message = nil }
                }.padding(10)
            }
        }
        .onChange(of: current?.revision, initial: true) { _, _ in
            guard !library.refreshing || library.selected == current?.url else { return }
            select(current)
        }
        .onChange(of: library.refreshing) { _, busy in
            if !busy { select(current) }
        }
        .onAppear { library.installSearchKeys(handleSearchKey) }
        .onChange(of: library.inspecting, initial: true) { _, inspecting in
            if inspecting { searching = false }
        }
        .background(Button("Find") { searching = true }.keyboardShortcut("f").hidden())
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
    private var momentList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(moments.results.enumerated()), id: \.element.id) { index, result in
                        Button {
                            moments.move(index - moments.selected)
                            library.review(result)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(result.clip.title).font(.headline).lineLimit(1)
                                    Spacer()
                                    Text(clipTime(result.seconds)).monospacedDigit()
                                }
                                Text("\(result.before)\(Text(result.match).bold())\(result.after)").lineLimit(3)
                                Text((result.related ? "Related · " : "") + result.source).font(.caption).foregroundStyle(.secondary)
                            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(index == moments.selected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).id(result.id).contextMenu { actions(result.clip) }
                    }
                    if let notice = moments.notice { Text(notice).foregroundStyle(.secondary).padding(10) }
                }.padding(8)
            }
            .onChange(of: moments.selected) { _, index in
                if moments.results.indices.contains(index) { proxy.scrollTo(moments.results[index].id) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            Text(library.inspecting ? "Esc  Back to results" : "↑ ↓  Select     ↩  Inspect")
                .font(.caption).foregroundStyle(.secondary).padding(10)
        }.frame(minWidth: 260, idealWidth: 300, maxWidth: 350)
    }

    private func handleSearchKey(_ event: NSEvent) -> Bool {
        if event.keyCode == 53, library.trimRange != nil {
            library.cancelTrim()
            return true
        }
        guard !moments.query.isEmpty, renaming == nil, deleting == nil,
              (event.window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        if event.keyCode == 53 && library.inspecting {
            library.inspecting = false
            searching = true
            return true
        }
        guard searching, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        switch event.keyCode {
        case 125: moments.move(1)
        case 126: moments.move(-1)
        case 36, 76:
            if moments.results.indices.contains(moments.selected) {
                library.review(moments.results[moments.selected])
            }
        default: return false
        }
        return true
    }

    private func select(_ clip: SavedClip?) {
        guard let clip else { library.stopPlayback(); return }
        if library.selected != clip.url { library.selected = clip.url }
        library.prepare(clip)
    }

    private func details(_ clip: SavedClip) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(clip.title).font(.title2.bold()).lineLimit(1).textSelection(.enabled)
                    HStack {
                        Text(clip.date.formatted(date: .abbreviated, time: .shortened))
                        if let range = library.screenRange, range.lowerBound > 0 {
                            Text("· Screen starts at " + clipTime(range.lowerBound))
                        }
                        if library.screenExports.contains(clip.url) { Text("· Saving screen…") }
                        if library.stereoExports.contains(clip.url) { Text("· Saving stereo copy…") }
                    }.foregroundStyle(.secondary).font(.callout).lineLimit(1)
                }
                Spacer()
                Menu { actions(clip) } label: { Image(systemName: "ellipsis.circle").font(.title2) }
                    .menuStyle(.borderlessButton).fixedSize().help("Clip actions").accessibilityLabel("Clip actions")
            }
            if let issue = library.clipErrors[clip.url] {
                HStack {
                    Text(issue.message).lineLimit(2)
                    Button("Retry") {
                        switch issue.retry {
                        case .playback(let time): library.playMoment(clip, at: time ?? 0)
                        case .transcription(let engine): library.transcribe(clip, using: engine)
                        case .stereo(let quality): library.makeStereoCopy(clip, quality: quality)
                        }
                    }
                    Button("Dismiss") { library.clipErrors[clip.url] = nil }
                }.font(.caption)
            }
            ReviewPlayer(library: library, clip: clip).id(clip.revision)
            if !clip.screenOnly {
                Divider()
                TranscriptPanel(library: library, clip: clip).id(clip.url)
            }
        }.padding(18)
    }

    @ViewBuilder private func actions(_ clip: SavedClip) -> some View {
        let busy = library.savingTrim == clip.url || library.transcribing.contains(clip.url) || library.stereoExports.contains(clip.url) || library.screenExports.contains(clip.url)
        Button("Edit title…") {
            renamingFiles = false
            renameText = clip.displayTitle ?? (ClipTitles.hasDefaultFilename(clip.url) ? "" : clip.title)
            renaming = clip
        }
        Button("Rename files…") {
            renamingFiles = true
            renameText = clip.url.deletingPathExtension().lastPathComponent
            renaming = clip
        }.disabled(busy)
        Button("Show in Finder") { library.reveal(clip) }
        if !clip.screenOnly {
            if clip.hasScreen {
                Button("Open screen externally") { library.stopPlayback(); library.openVideo(clip) }
            }
            Menu("Make stereo copy") {
                Button("Standard · 192 kbps") { library.makeStereoCopy(clip) }
                Button("Compact · 96 kbps") { library.makeStereoCopy(clip, quality: .compact) }
            }.disabled(library.stereoExports.contains(clip.url))
        }
        Divider()
        Button("Move to Trash…", role: .destructive) { deleting = clip }.disabled(busy)
    }
}

private struct ClipThumbnail: View {
    let clip: SavedClip
    @State private var image: CGImage?
    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            else { Image(systemName: "display").foregroundStyle(.secondary) }
        }.frame(width: 50, height: 34).clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: clip.revision) {
            image = nil
            let result = await ReviewMedia.thumbnail(clip.movieURL)
            if !Task.isCancelled { image = result }
        }
    }
}

private struct MovieView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

private struct ReviewPlayer: View {
    @ObservedObject var library: ClipLibrary
    let clip: SavedClip
    @State private var videoAspect: CGFloat = 16.0 / 10
    @State private var peaks: [Float] = []
    @State private var dragOrigin: Double?
    @State private var startText = ""
    @State private var endText = ""
    private var position: Double { library.loaded == clip.url ? library.playbackPosition : 0 }

    var body: some View {
        if clip.hasScreen {
            ZStack {
                Color.black
                if library.screenTime != nil || (clip.screenOnly && library.screenRange != nil) { MovieView(player: library.player) }
                else if clip.screenOnly {
                    if library.clipErrors[clip.url] != nil { Text("Screen unavailable").foregroundStyle(.white) }
                    else { ProgressView() }
                }
                else {
                    VStack {
                        Label("Audio only", systemImage: "waveform")
                        if library.screenRange == nil && library.player.currentItem != nil {
                            Text("Screen timing or video unavailable").font(.caption)
                        }
                    }.foregroundStyle(.white)
                }
            }
            .aspectRatio(videoAspect, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .frame(maxWidth: .infinity)
            .layoutPriority(1)
            .onReceive(library.player.publisher(for: \.currentItem)
                .map { item in item?.publisher(for: \.presentationSize).eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher() }
                .switchToLatest()
                .receive(on: DispatchQueue.main)) { size in
                    if size.width > 0, size.height > 0 { videoAspect = size.width / size.height }
                }
        }
        if !clip.screenOnly {
            Canvas { context, size in
                guard !peaks.isEmpty else { return }
                let step = size.width / CGFloat(peaks.count)
                for (index, peak) in peaks.enumerated() {
                    let height = max(1, CGFloat(min(1, sqrt(Double(peak)))) * size.height)
                    let rect = CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2, width: max(1, step * 0.75), height: height)
                    context.fill(Path(rect), with: .color(rect.minX < size.width * position / clip.duration ? .accentColor : .secondary.opacity(0.55)))
                }
            }.frame(height: clip.hasScreen ? 42 : 110)
            .contentShape(Rectangle())
            .overlay { GeometryReader { proxy in
                Color.clear.contentShape(Rectangle()).onTapGesture { point in
                    library.seek(clip, to: point.x / max(1, proxy.size.width) * clip.duration)
                }
            } }
            .task {
                let work = Task.detached(priority: .utility) { try ReviewMedia.waveform(clip.url) }
                peaks = (try? await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })) ?? []
            }
            .overlay { if let range = library.trimRange { handles(range) } }
        } else if let range = library.trimRange {
            handles(range).frame(height: 36)
        }
        if library.trimRange == nil {
            Slider(value: Binding(get: { min(position, clip.duration) }, set: { library.seek(clip, to: $0) }),
                   in: 0...max(0.01, clip.duration)).accessibilityLabel("Playback position")
        }
        HStack(spacing: 18) {
            Text(clipTime(position))
            Spacer()
            Button { library.seek(clip, to: position - 10) } label: {
                Image(systemName: "gobackward.10").frame(width: 28, height: 28).contentShape(Rectangle())
            }.help("Back 10 seconds").accessibilityLabel("Back 10 seconds")
            Button { library.togglePlayback(clip) } label: {
                Image(systemName: library.playing == clip.url ? "pause.fill" : "play.fill").font(.title2).frame(width: 32, height: 28).contentShape(Rectangle())
            }.keyboardShortcut(.space, modifiers: []).help(library.playing == clip.url ? "Pause" : "Play").accessibilityLabel(library.playing == clip.url ? "Pause" : "Play")
            Button { library.seek(clip, to: position + 10) } label: {
                Image(systemName: "goforward.10").frame(width: 28, height: 28).contentShape(Rectangle())
            }.help("Forward 10 seconds").accessibilityLabel("Forward 10 seconds")
            Spacer()
            if let range = library.trimRange {
                Text(time(range.upperBound - range.lowerBound) + " selected").foregroundStyle(.secondary)
            } else {
                Text(clipTime(clip.duration))
                if library.savingTrim == nil {
                    Button { library.beginTrim(clip) } label: { Label("Trim", systemImage: "scissors") }
                        .buttonStyle(.bordered)
                        .disabled(library.screenExports.contains(clip.url) || (clip.hasScreen && library.screenRange == nil))
                }
            }
        }.buttonStyle(.plain).font(.body.monospacedDigit())
        if let range = library.trimRange {
            HStack {
                Text("Start")
                TextField("m:ss", text: $startText).frame(width: 78).accessibilityLabel("Trim start time")
                Text("End")
                TextField("m:ss", text: $endText).frame(width: 78).accessibilityLabel("Trim end time")
                Spacer()
                Button("Cancel") { library.cancelTrim() }
                Button("Save a copy") { library.saveTrim(clip) }
                    .buttonStyle(.borderedProminent).disabled(!validFields)
            }
            .monospacedDigit()
            .onChange(of: range, initial: true) { _, value in
                if parse(startText).map(time) != time(value.lowerBound) { startText = time(value.lowerBound) }
                if parse(endText).map(time) != time(value.upperBound) { endText = time(value.upperBound) }
            }
            .onChange(of: startText) { _, _ in applyFields() }
            .onChange(of: endText) { _, _ in applyFields() }
            if !validFields {
                Text("Enter start and end as m:ss within the clip.").font(.caption).foregroundStyle(.secondary)
            } else if clip.hasCompanion, let screen = library.screenRange {
                let start = max(range.lowerBound, screen.lowerBound)
                let end = min(range.upperBound, screen.upperBound)
                if end <= start {
                    Text("Audio only · No screen in this selection").font(.caption)
                } else if start > range.lowerBound || end < range.upperBound {
                    Text("Screen in copy: \(time(start - range.lowerBound))–\(time(end - range.lowerBound))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if library.savingTrim != nil {
            HStack {
                ProgressView().controlSize(.small)
                Text("Saving trimmed copy…")
                Button("Cancel") { library.cancelTrimExport() }
            }
        }
    }

    private func time(_ seconds: Double) -> String {
        let ms = Int((seconds * 1000).rounded())
        return String(format: "%d:%02d", ms / 60000, ms / 1000 % 60)
            + (ms % 1000 == 0 ? "" : String(format: ".%03d", ms % 1000))
    }

    private func parse(_ text: String) -> Double? {
        let parts = text.components(separatedBy: ":")
        guard parts.count == 2, parts[0].allSatisfy(\.isNumber),
              parts[1].allSatisfy({ $0.isNumber || $0 == "." }),
              (parts[1].components(separatedBy: ".").dropFirst().first?.count ?? 0) <= 3,
              let minutes = Int(parts[0]), minutes >= 0,
              let seconds = Double(parts[1]), seconds >= 0, seconds < 60 else { return nil }
        let value = Double(minutes) * 60 + seconds
        return value == Double((clip.duration * 1000).rounded()) / 1000 ? clip.duration : value
    }

    private var validFields: Bool {
        guard let start = parse(startText), let end = parse(endText) else { return false }
        return start < end && end <= clip.duration
    }

    private func applyFields() {
        guard validFields, let start = parse(startText), let end = parse(endText),
              let range = library.trimRange, time(start) != time(range.lowerBound) || time(end) != time(range.upperBound)
        else { return }
        library.updateTrim(clip, range: start..<end)
    }

    private func handles(_ range: Range<Double>) -> some View {
        GeometryReader { proxy in
            let scale = proxy.size.width / clip.duration
            let left = range.lowerBound * scale
            let right = range.upperBound * scale
            ZStack(alignment: .leading) {
                Color.black.opacity(0.18)
                Rectangle().fill(Color.accentColor.opacity(0.25))
                    .overlay(Rectangle().stroke(Color.accentColor, lineWidth: 2))
                    .frame(width: right - left).offset(x: left)
                Rectangle().fill(.primary).frame(width: 1).offset(x: position * scale)
                ForEach([true, false], id: \.self) { first in
                    RoundedRectangle(cornerRadius: 4).fill(Color.accentColor)
                        .overlay(Image(systemName: "pause.fill").font(.caption2).foregroundStyle(.white))
                        .frame(width: 14).padding(.horizontal, 3).contentShape(Rectangle())
                        .offset(x: first ? left - 18 : right - 2)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trim"))
                            .onChanged { drag in
                                let origin = dragOrigin ?? (first ? range.lowerBound : range.upperBound)
                                dragOrigin = origin
                                let seconds = ((origin + drag.translation.width / scale) * 10).rounded() / 10
                                if first {
                                    let start = max(0, min(seconds, range.upperBound - 0.1))
                                    library.updateTrim(clip, range: start..<range.upperBound)
                                } else {
                                    let end = min(clip.duration, max(seconds, range.lowerBound + 0.1))
                                    library.updateTrim(clip, range: range.lowerBound..<end)
                                }
                            }.onEnded { _ in dragOrigin = nil })
                        .accessibilityLabel(first ? "Trim start" : "Trim end")
                        .accessibilityValue(time(first ? range.lowerBound : range.upperBound))
                        .accessibilityAdjustableAction { direction in
                            let delta: Double = direction == .increment ? 1 : -1
                            if first {
                                let start = max(0, min(range.lowerBound + delta, range.upperBound - 0.1))
                                library.updateTrim(clip, range: start..<range.upperBound)
                            } else {
                                let end = min(clip.duration, max(range.upperBound + delta, range.lowerBound + 0.1))
                                library.updateTrim(clip, range: range.lowerBound..<end)
                            }
                        }
                }
            }.coordinateSpace(name: "trim")
        }
    }
}

private struct TranscriptPanel: View {
    @ObservedObject var library: ClipLibrary
    let clip: SavedClip
    @State private var follow = true
    @State private var sentences: [TranscriptSegment] = []
    @State private var engine = TranscriptEngine.apple

    var body: some View {
        let document = library.transcriptIndex[clip.url]
        let busy = library.transcribing.contains(clip.url)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Transcript").font(.headline)
                Spacer()
                if busy {
                    ProgressView().controlSize(.small)
                    Text(library.transcriptStatus[clip.url] ?? "Transcribing…").font(.caption)
                    Button("Cancel") { library.cancelTranscription(clip.url) }
                } else if library.transcriptionQueue.contains(clip.url) {
                    Text("Queued for transcription").foregroundStyle(.secondary)
                } else {
                    Picker("Engine", selection: $engine) {
                        ForEach(TranscriptEngine.allCases) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().fixedSize()
                    Button(document == nil ? "Transcribe" : "Transcribe again") { library.transcribe(clip, using: engine) }
                }
                if let document {
                    Button { library.copyTranscript(document) } label: { Image(systemName: "doc.on.doc") }.help("Copy transcript").accessibilityLabel("Copy transcript")
                    Toggle("Follow playback", isOn: $follow)
                }
            }.controlSize(.small)
            if let document, !document.segments.isEmpty {
                let time = library.playbackPosition
                let active = sentences.last { $0.start <= time && time < $0.end }?.id
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(sentences) { segment in
                                Button { library.seek(clip, to: segment.start) } label: {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(clipTime(segment.start)).monospacedDigit().frame(width: 54, alignment: .leading)
                                        Text(segment.source).font(.caption).foregroundStyle(.secondary)
                                        Text(segment.text).multilineTextAlignment(.leading)
                                    }.padding(7).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(active == segment.id ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain).id(segment.id)
                                    .accessibilityAddTraits(active == segment.id ? .isSelected : [])
                            }
                        }
                    }
                    .onScrollPhaseChange { _, phase in
                        if phase == .interacting || phase == .tracking { follow = false }
                    }
                    .onChange(of: active, initial: true) { _, id in
                        if follow, let id { proxy.scrollTo(id, anchor: .center) }
                    }
                    .onChange(of: follow) { _, enabled in
                        if enabled, let id = active ?? sentences.last(where: { $0.start <= time })?.id ?? sentences.first?.id {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                }
            } else if clip.unreadableTranscript {
                Text("Couldn’t read the saved transcript. Transcribe again to replace it.").foregroundStyle(.secondary)
            } else {
                Text(document != nil ? "No speech detected." : engine == .parakeet ? "Parakeet downloads a model on first use. Audio stays on your Mac." : "No transcript yet.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: document?.segments.map(\.id), initial: true) { _, _ in
            sentences = document?.reviewSentences ?? []
        }
        .frame(minHeight: clip.hasScreen ? 130 : 90, idealHeight: 165, maxHeight: clip.hasScreen ? 210 : .infinity)
    }
}
