import Foundation
import AppKit
import AVFoundation
import SwiftUI

enum ClipFilter: String, CaseIterable {
    case all = "All clips", today = "Today", yesterday = "Yesterday", audio = "Audio only", screen = "With screen"

    func includes(_ clip: SavedClip) -> Bool {
        switch self {
        case .all: return true
        case .today: return Calendar.current.isDateInToday(clip.date)
        case .yesterday: return Calendar.current.isDateInYesterday(clip.date)
        case .audio: return !clip.hasScreen
        case .screen: return clip.hasScreen
        }
    }
}

struct SavedClip: Identifiable, Equatable {
    let url: URL
    let date: Date
    let bytes: Int64
    let duration: TimeInterval
    var displayTitle: String? = nil
    var revision = UUID()
    var hasCompanion = false
    var hasScreen: Bool { screenOnly || hasCompanion }
    var unreadableTranscript = false
    var movieURL: URL { screenOnly ? url : url.appendingPathExtension("mov") }
    var screenOnly: Bool { url.pathExtension == "mov" }
    var id: URL { url }
    var title: String { displayTitle ?? url.deletingPathExtension().lastPathComponent }
}

final class ClipLibrary: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = ClipLibrary()
    @Published private(set) var clips: [SavedClip] = []
    @Published var selected: URL?
    @Published private(set) var playing: URL?
    @Published private(set) var loaded: URL?
    // Playhead ticks should redraw only the player and transcript, not rerun library search.
    @Observable fileprivate final class Playhead { var seconds: TimeInterval = 0 }
    private let playhead = Playhead()
    private(set) var playbackPosition: TimeInterval {
        get { playhead.seconds }
        set { playhead.seconds = newValue }
    }
    @Published private(set) var transcribing: Set<URL> = []
    @Published private(set) var stereoExports: Set<URL> = []
    struct ClipIssue {
        enum Retry {
            case playback(TimeInterval?)
            case transcription(TranscriptEngine)
            case stereo(ClipOperations.StereoQuality)
        }
        let message: String
        let retry: Retry
    }
    @Published var clipErrors: [URL: ClipIssue] = [:]
    @Published var error: String?
    @Published var message: String?
    @Published private(set) var transcriptStatus: [URL: String] = [:]
    @Published private(set) var transcriptIndex: [URL: TranscriptDocument] = [:]
    private(set) var exactSearchIndex: [URL: Set<UInt32>] = [:]
    @Published private(set) var transcriptionQueue: [URL] = []
    @Published var screenExports: Set<URL> = []
    private var transcriptTasks: [URL: Task<Void, Never>] = [:]
    private var titleTask: Task<Void, Never>?
    private var activeAutomaticURL: URL?
    private let automaticQueueKey = "pendingAutomaticTranscriptions"
    let player = AVPlayer()
    @Published private(set) var screenRange: Range<Double>?
    @Published private(set) var refreshing = false
    @Published var filter = ClipFilter.all
    private var mediaRevision: UUID?
    private var preparation: Task<Void, Never>?
    private var statusObservation: NSKeyValueObservation?
    private var notifications: [NSObjectProtocol] = []
    private var timeObserver: Any?
    private var seeking = false

    override init() {
        super.init()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 15), queue: .main) { [weak self] time in
            guard let self, !self.seeking, self.playing != nil, time.isNumeric, self.player.rate > 0 else { return }
            self.playbackPosition = time.seconds
        }
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        clearItem()
    }
    private var window: ClipWindow?
    func installSearchKeys(_ handler: @escaping (NSEvent) -> Bool) {
        window?.handleSearchKey = handler
    }
    private var refreshGeneration = 0
    private var refreshTask: Task<Void, Never>?
    private struct FileStamp: Equatable {
        let size: Int64
        let modified: Date
        let inode: UInt64

        static func read(_ url: URL) -> FileStamp? {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            let time = info.st_mtimespec
            let date = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
            return FileStamp(size: info.st_size, modified: date, inode: info.st_ino)
        }
    }
    private struct CachedClip {
        let movie: FileStamp?
        let timing: FileStamp?
        let audio: FileStamp
        let transcript: FileStamp?
        let title: FileStamp?
        let clip: SavedClip
        let document: TranscriptDocument?
        let trigrams: Set<UInt32>?
    }
    private var refreshCache: [URL: CachedClip] = [:]
    private var directory: URL { ReplayModel.shared.clipsDirectory }

    let moments = MomentSearch()
    @Published var inspecting = false
    @Published var searchText = "" {
        didSet {
            guard oldValue != searchText else { return }
            inspecting = false
            moments.update(searchText)
        }
    }

    func inspect(_ result: ClipSearchResult, query: String) {
        open(selecting: result.clip.url)
        searchText = query
        review(result)
    }

    func review(_ result: ClipSearchResult) {
        cancelTrim()
        moments.preferredID = result.id
        inspecting = true
        selected = result.clip.url
        player.pause()
        playing = nil
        seek(result.clip, to: result.seconds)
    }

    func open(selecting url: URL? = nil) {
        if let url {
            filter = .all
            searchText = ""
            selected = url
        }
        refresh()
        if window == nil {
            moments.start(self)
            let window = ClipWindow(contentRect: NSRect(x: 0, y: 0, width: 872, height: 720), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            self.window = window
            window.delegate = self
            window.title = "Your Clips"; window.minSize = NSSize(width: 760, height: 540); window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ClipLibraryView(library: self, moments: moments))
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        stopPlayback()
        searchText = ""
        moments.close()
        window?.contentView = nil
        window = nil
    }
    func openFolder() {
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); NSWorkspace.shared.open(directory) }
        catch { self.error = "Could not open clips folder: \(error.localizedDescription)" }
    }
    func refresh() {
        refreshing = true
        refreshGeneration += 1; let generation = refreshGeneration; let directory = directory
        refreshTask?.cancel()
        let cache = refreshCache
        refreshTask = Task.detached(priority: .utility) { [weak self] in
            // Enumeration can resolve a symlink in the parent directory. Keep the same URL identity as the exporter.
            let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [], options: [.skipsHiddenFiles])) ?? []
            let urls = entries.map { directory.appendingPathComponent($0.lastPathComponent, isDirectory: false) }
            var nextCache: [URL: CachedClip] = [:]
            for url in urls where url.pathExtension.lowercased() == "m4a" ||
                (url.pathExtension == "mov" && url.deletingPathExtension().pathExtension.lowercased() != "m4a") {
                guard let audio = FileStamp.read(url) else { continue }
                let transcript = FileStamp.read(TranscriptFiles.url(for: url))
                let title = FileStamp.read(ClipTitles.url(for: url))
                if Task.isCancelled { return }
                let previous = cache[url]
                let base: SavedClip
                if let previous, previous.audio == audio {
                    base = previous.clip
                } else if url.pathExtension == "mov" {
                    guard let duration = try? await AVURLAsset(url: url).load(.duration).seconds,
                          duration.isFinite, duration > 0 else { continue }
                    base = SavedClip(url: url, date: audio.modified, bytes: audio.size, duration: duration)
                } else {
                    guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else { continue }
                    base = SavedClip(url: url, date: audio.modified, bytes: audio.size, duration: Double(file.length) / file.processingFormat.sampleRate)
                }
                let document: TranscriptDocument?
                let trigrams: Set<UInt32>?
                if let previous, previous.transcript == transcript {
                    document = previous.document
                    trigrams = previous.trigrams
                } else {
                    document = transcript == nil ? nil : TranscriptFiles.read(url)
                    trigrams = document.flatMap(TranscriptSearch.trigrams)
                }
                var clip = base
                let movie = FileStamp.read(clip.movieURL)
                let timing = FileStamp.read(CaptionFiles.timingURL(for: url))
                clip.hasCompanion = !clip.screenOnly && movie != nil
                clip.unreadableTranscript = transcript != nil && document == nil
                if previous?.movie != movie || previous?.timing != timing { clip.revision = UUID() }
                if let previous, previous.title == title, previous.transcript == transcript {
                    clip.displayTitle = previous.clip.displayTitle
                } else {
                    clip.displayTitle = title == nil ? nil : ClipTitles.read(for: url)
                    if clip.displayTitle == nil, ClipTitles.hasDefaultFilename(url), let document {
                        clip.displayTitle = ClipTitles.fallback(for: document)
                    }
                }
                nextCache[url] = CachedClip(movie: movie, timing: timing, audio: audio, transcript: transcript, title: title, clip: clip, document: document, trigrams: trigrams)
            }
            let result = urls.compactMap { nextCache[$0]?.clip }.sorted { $0.date > $1.date }
            let transcripts = nextCache.compactMapValues(\.document)
            let index = nextCache.compactMapValues(\.trigrams)
            await MainActor.run { [weak self, nextCache] in
                guard let self, self.refreshGeneration == generation else { return }
                self.refreshing = false
                self.refreshCache = nextCache
                self.clips = result
                self.exactSearchIndex = index
                self.transcriptIndex = transcripts
                if let selected = self.selected, !result.contains(where: { $0.url == selected }) {
                    self.stopPlayback()
                    self.selected = nil
                }
            }
        }
    }

    var screenTime: Double? {
        guard let screenRange, screenRange.contains(playbackPosition) else { return nil }
        return playbackPosition - screenRange.lowerBound
    }

    func prepare(_ clip: SavedClip) {
        guard loaded != clip.url || mediaRevision != clip.revision else { return }
        let resume = loaded == clip.url && playing != nil
        let position = loaded == clip.url ? min(playbackPosition, clip.duration) : 0
        stopPlayback()
        loaded = clip.url
        mediaRevision = clip.revision
        playbackPosition = position
        if resume { playing = clip.url }
        preparation = Task { @MainActor [weak self] in
            let media = await ReviewMedia.load(clip)
            guard !Task.isCancelled, let self else { return }
            self.install(media, for: clip)
        }
    }

    private func install(_ media: ReviewMedia, for clip: SavedClip) {
        screenRange = media.screen
        let item = AVPlayerItem(asset: media.asset)
        item.forwardPlaybackEndTime = previewEnd
        player.replaceCurrentItem(with: item)
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    self.movePlayer()
                case .failed:
                    self.playbackFailed(clip)
                default: break
                }
            }
        }
        for name in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification] {
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] note in
                guard let self, self.player.currentItem === item else { return }
                if note.name == AVPlayerItem.failedToPlayToEndTimeNotification {
                    self.playbackFailed(clip)
                } else {
                    self.playing = nil
                    self.playbackPosition = self.trimRange?.upperBound ?? clip.duration
                }
            })
        }
    }

    private func playbackFailed(_ clip: SavedClip) {
        if screenRange != nil && !clip.screenOnly {
            clearItem()
            install(ReviewMedia(asset: AVURLAsset(url: clip.url), screen: nil), for: clip)
        } else {
            let time = playbackPosition
            stopPlayback()
            clipErrors[clip.url] = ClipIssue(message: "Could not play this clip.", retry: .playback(time))
        }
    }

    private func movePlayer() {
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        seeking = true
        let target = CMTime(seconds: playbackPosition, preferredTimescale: 48000)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard finished, let self, self.player.currentItem === item else { return }
                self.seeking = false
                if self.playing != nil { self.player.play() }
            }
        }
    }

    @Published private(set) var trimRange: Range<Double>?
    @Published private(set) var savingTrim: URL?
    private var trimTask: Task<Void, Never>?

    private var previewEnd: CMTime {
        guard let trimRange else { return .invalid }
        return CMTime(seconds: trimRange.upperBound, preferredTimescale: 48_000)
    }

    func beginTrim(_ clip: SavedClip) {
        prepare(clip)
        var range = 0..<clip.duration
        if inspecting, moments.results.indices.contains(moments.selected) {
            let match = moments.results[moments.selected]
            if match.clip.url == clip.url {
                let frames = ExcerptRange(match: match.seconds, duration: clip.duration, screen: []).audio
                range = (Double(frames.lowerBound) / 48_000)..<min(clip.duration, Double(frames.upperBound) / 48_000)
            }
        }
        updateTrim(clip, range: range)
    }

    func updateTrim(_ clip: SavedClip, range: Range<Double>) {
        guard loaded == clip.url, !range.isEmpty, range.lowerBound >= 0, range.upperBound <= clip.duration else { return }
        player.pause()
        playing = nil
        trimRange = range
        player.currentItem?.forwardPlaybackEndTime = previewEnd
        seek(clip, to: range.lowerBound)
    }

    func cancelTrim() {
        guard trimRange != nil else { return }
        player.pause()
        playing = nil
        trimRange = nil
        player.currentItem?.forwardPlaybackEndTime = .invalid
    }

    func cancelTrimExport() { trimTask?.cancel() }

    @MainActor func saveTrim(_ clip: SavedClip) {
        guard let range = trimRange, loaded == clip.url, savingTrim == nil else { return }
        cancelTrim()
        savingTrim = clip.url
        error = nil
        message = nil
        trimTask = Task {
            defer { savingTrim = nil; trimTask = nil }
            do {
                let url = try await ClipOperations.trim(clip, range: range)
                message = "Saved " + url.lastPathComponent
                refresh()
            } catch {
                if !Task.isCancelled { self.error = "Could not save the copy: " + error.localizedDescription }
                if loaded == clip.url && trimRange == nil { updateTrim(clip, range: range) }
            }
        }
    }

    func togglePlayback(_ clip: SavedClip) {
        selected = clip.url
        prepare(clip)
        if playing != nil {
            player.pause()
            playing = nil
        } else {
            if case .playback = clipErrors[clip.url]?.retry { clipErrors[clip.url] = nil }
            playing = clip.url
            if playbackPosition >= (trimRange?.upperBound ?? clip.duration) { seek(clip, to: trimRange?.lowerBound ?? 0) }
            else if player.currentItem?.status == .readyToPlay && !seeking { player.play() }
        }
    }

    func playMoment(_ clip: SavedClip, at seconds: TimeInterval) {
        cancelTrim()
        open(selecting: clip.url)
        seek(clip, to: min(seconds, max(0, clip.duration - 0.05)))
        if playing == nil { togglePlayback(clip) }
    }

    func seek(_ clip: SavedClip, to seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        prepare(clip)
        playbackPosition = max(trimRange?.lowerBound ?? 0, min(trimRange?.upperBound ?? clip.duration, seconds))
        movePlayer()
    }

    #if TIMEFOLD_TESTING
    func setPlaybackVolumeForTest(_ volume: Float) { player.volume = volume }
    #endif
    private func clearItem() {
        statusObservation = nil
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        notifications.removeAll()
        player.pause()
        player.replaceCurrentItem(with: nil)
        screenRange = nil
        seeking = false
    }

    func stopPlayback() {
        trimRange = nil
        preparation?.cancel()
        clearItem()
        playing = nil
        loaded = nil
        playbackPosition = 0
    }
    func resumeAutomaticTranscriptions() {
        guard #available(macOS 26.0, *), ReplayModel.shared.automaticallyTranscribe else { return }
        let base = directory.standardizedFileURL
        for path in UserDefaults.standard.stringArray(forKey: automaticQueueKey) ?? [] {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard url.deletingLastPathComponent() == base, !transcriptionQueue.contains(url), FileManager.default.fileExists(atPath: url.path), !FileManager.default.fileExists(atPath: TranscriptFiles.url(for: url).path) else { continue }
            transcriptionQueue.append(url)
        }
        persistAutomaticQueue(); startNextAutomaticTranscription()
    }
    private func persistAutomaticQueue() {
        UserDefaults.standard.set(([activeAutomaticURL].compactMap { $0 } + transcriptionQueue).map(\.path), forKey: automaticQueueKey)
    }
    func enqueueAutomaticTranscription(_ url: URL) {
        guard #available(macOS 26.0, *), ReplayModel.shared.automaticallyTranscribe, !FileManager.default.fileExists(atPath: TranscriptFiles.url(for: url).path), !transcribing.contains(url), !transcriptionQueue.contains(url) else { return }
        transcriptionQueue.append(url)
        persistAutomaticQueue(); startNextAutomaticTranscription()
    }
    private func startNextAutomaticTranscription() {
        guard ReplayModel.shared.automaticallyTranscribe, activeAutomaticURL == nil, !transcriptionQueue.isEmpty else { return }
        let url = transcriptionQueue.removeFirst()
        if transcribing.contains(url) { persistAutomaticQueue(); startNextAutomaticTranscription(); return }
        activeAutomaticURL = url; persistAutomaticQueue()
        guard let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else { activeAutomaticURL = nil; persistAutomaticQueue(); startNextAutomaticTranscription(); return }
        let clip = SavedClip(url: url, date: info.contentModificationDate ?? .distantPast, bytes: Int64(info.fileSize ?? 0), duration: Double(file.length) / file.processingFormat.sampleRate)
        transcribe(clip, using: .apple, automatic: true)
    }
    func transcribe(_ clip: SavedClip, using engine: TranscriptEngine, automatic: Bool = false) {
        guard !transcribing.contains(clip.url) else { return }
        if !automatic { transcriptionQueue.removeAll { $0 == clip.url }; persistAutomaticQueue() }
        transcribing.insert(clip.url); clipErrors[clip.url] = nil
        transcriptStatus[clip.url] = engine == .parakeet ? "Preparing Parakeet…" : "Transcribing…"
        let originalBytes = clip.bytes; let originalDate = clip.date
        transcriptTasks[clip.url] = Task { @MainActor [weak self] in
            defer {
                self?.transcriptStatus[clip.url] = nil
                self?.transcribing.remove(clip.url)
                self?.transcriptTasks[clip.url] = nil
                if automatic { self?.activeAutomaticURL = nil; self?.persistAutomaticQueue() }
                self?.startNextAutomaticTranscription()
            }
            do {
                let worker = Task.detached(priority: .utility) {
                    try await Transcription.run(url: clip.url, engine: engine) { _ in }
                }
                let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                try Task.checkCancellation()
                let info = try clip.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                guard Int64(info.fileSize ?? -1) == originalBytes, info.contentModificationDate.map({ abs($0.timeIntervalSince(originalDate)) < 0.000001 }) == true else { throw ReplayError.message("The clip changed while it was being transcribed.") }
                try TranscriptFiles.write(result, for: clip.url)
                do { try CaptionFiles.synchronize(for: clip.url) }
                catch { self?.error = "Transcript saved, but captions could not be prepared: \(error.localizedDescription)" }
                self?.exactSearchIndex.removeValue(forKey: clip.url)
                self?.transcriptIndex[clip.url] = result
                self?.refresh()
                self?.suggestTitle(for: clip, transcript: result)
            } catch {
                if !(error is CancellationError) { self?.clipErrors[clip.url] = ClipIssue(message: "Could not transcribe: \(error.localizedDescription)", retry: .transcription(engine)) }
            }
        }
    }
    private func suggestTitle(for clip: SavedClip, transcript: TranscriptDocument) {
        guard #available(macOS 26.0, *), titleTask == nil,
              ClipTitles.hasDefaultFilename(clip.url), ClipTitles.read(for: clip.url) == nil else { return }
        titleTask = Task { @MainActor [weak self] in
            let suggestion = await Task.detached(priority: .utility) { await ClipTitles.generate(for: transcript) }.value
            guard let self else { return }
            defer { self.titleTask = nil }
            guard let suggestion, ClipTitles.read(for: clip.url) == nil,
                  TranscriptFiles.read(clip.url)?.created == transcript.created,
                  let info = try? clip.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  Int64(info.fileSize ?? -1) == clip.bytes, info.contentModificationDate.map({ abs($0.timeIntervalSince(clip.date)) < 0.000001 }) == true else { return }
            // Library edits and the final commit both run on the main thread.
            try? ClipTitles.write(suggestion, for: clip.url)
            self.refresh()
        }
    }

    func editTitle(_ clip: SavedClip, to title: String) {
        do {
            guard FileManager.default.fileExists(atPath: clip.url.path) else { throw ReplayError.message("This clip is no longer available.") }
            try ClipTitles.write(title, for: clip.url)
            refresh()
        } catch { self.error = "Could not save clip title: \(error.localizedDescription)" }
    }

    func cancelTranscription(_ url: URL) {
        transcriptStatus[url] = "Cancelling…"; transcriptTasks[url]?.cancel()
    }
    func setAutomaticTranscription(_ enabled: Bool) {
        if enabled { resumeAutomaticTranscriptions() }
        else {
            transcriptionQueue.removeAll()
            if let url = activeAutomaticURL { transcriptTasks[url]?.cancel() }
            UserDefaults.standard.removeObject(forKey: automaticQueueKey)
        }
    }
    func copyTranscript(_ transcript: TranscriptDocument) {
        let text = transcript.segments.map { segment in
            let seconds = max(0, Int(segment.start)); let time = String(format: "%02d:%02d", seconds / 60, seconds % 60)
            return "[\(time)] \(segment.source): \(segment.text)"
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }
    func reveal(_ clip: SavedClip) { NSWorkspace.shared.activateFileViewerSelecting([clip.url]) }
    func rename(_ clip: SavedClip, to requested: String) {
        var name = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix("." + clip.url.pathExtension) { name.removeLast(4) }
        if clip.screenOnly && name.lowercased().hasSuffix(".m4a") { error = "Choose a name without .m4a."; return }
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":"), !name.hasPrefix("."), name.rangeOfCharacter(from: .controlCharacters) == nil else { error = "Choose a valid clip name."; return }
        let destination = clip.url.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(clip.url.pathExtension)
        guard destination != clip.url else { return }
        do {
            guard savingTrim != clip.url, !screenExports.contains(clip.url), !transcribing.contains(clip.url), !stereoExports.contains(clip.url) else { throw ReplayError.message("Wait for this clip to finish processing.") }
            if loaded == clip.url { stopPlayback() }
            let fm = FileManager.default
            let candidates = [(clip.url, destination), (TranscriptFiles.url(for: clip.url), TranscriptFiles.url(for: destination)), (clip.url.appendingPathExtension("mov"), destination.appendingPathExtension("mov")), (CaptionFiles.timingURL(for: clip.url), CaptionFiles.timingURL(for: destination)), (CaptionFiles.subtitleURL(for: clip.url), CaptionFiles.subtitleURL(for: destination)), (ClipTitles.url(for: clip.url), ClipTitles.url(for: destination))]
            let moves = candidates.filter { fm.fileExists(atPath: $0.0.path) }
            guard candidates.allSatisfy({ !fm.fileExists(atPath: $0.1.path) }) else { throw ReplayError.message("A clip or associated file with that name already exists.") }
            var completed: [(URL, URL)] = []
            do { for (source, target) in moves { try fm.moveItem(at: source, to: target); completed.append((source, target)) } }
            catch { for (source, target) in completed.reversed() { try? fm.moveItem(at: target, to: source) }; throw error }
            if let index = transcriptionQueue.firstIndex(of: clip.url) { transcriptionQueue[index] = destination; persistAutomaticQueue() }
            clipErrors[destination] = clipErrors.removeValue(forKey: clip.url)
            if ReplayModel.shared.lastSaved == clip.url { ReplayModel.shared.lastSaved = destination }
            selected = destination; refresh()
        }
        catch { self.error = "Could not rename clip: \(error.localizedDescription)" }
    }
    func trash(_ clip: SavedClip) {
        do {
            guard savingTrim != clip.url, !screenExports.contains(clip.url), !transcribing.contains(clip.url), !stereoExports.contains(clip.url) else { throw ReplayError.message("Wait for this clip to finish processing.") }
            if loaded == clip.url { stopPlayback() }
            let fm = FileManager.default
            let files = [clip.url, TranscriptFiles.url(for: clip.url), clip.url.appendingPathExtension("mov"), CaptionFiles.timingURL(for: clip.url), CaptionFiles.subtitleURL(for: clip.url), ClipTitles.url(for: clip.url)].filter { fm.fileExists(atPath: $0.path) }
            var moved: [(URL, URL)] = []
            do {
                for file in files { var trashed: NSURL?; try fm.trashItem(at: file, resultingItemURL: &trashed); if let trashed { moved.append((file, trashed as URL)) } }
            } catch { for (original, trashed) in moved.reversed() { try? fm.moveItem(at: trashed, to: original) }; throw error }
            transcriptionQueue.removeAll { $0 == clip.url }
            persistAutomaticQueue()
            clipErrors[clip.url] = nil
            if ReplayModel.shared.lastSaved == clip.url { ReplayModel.shared.lastSaved = nil }
            if selected == clip.url { selected = nil }; refresh()
        }
        catch { self.error = "Could not move clip to Trash: \(error.localizedDescription)" }
    }
    func openVideo(_ clip: SavedClip) {
        do {
            if !FileManager.default.fileExists(atPath: CaptionFiles.subtitleURL(for: clip.url).path) { try CaptionFiles.synchronize(for: clip.url) }
        } catch { self.error = "Could not prepare captions: \(error.localizedDescription)"; return }
        let video = clip.url.appendingPathExtension("mov")
        if let vlc = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.videolan.vlc") {
            NSWorkspace.shared.open([video], withApplicationAt: vlc, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
                if let error { DispatchQueue.main.async { self?.error = "Could not open VLC: \(error.localizedDescription)" } }
            }
        } else if !NSWorkspace.shared.open(video) { error = "Could not open the screen clip." }
    }
    func makeStereoCopy(_ clip: SavedClip, quality: ClipOperations.StereoQuality = .standard) {
        guard !stereoExports.contains(clip.url) else { return }; stereoExports.insert(clip.url); clipErrors[clip.url] = nil; message = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try ClipOperations.stereoCopy(of: clip.url, quality: quality) }
            DispatchQueue.main.async { [weak self] in self?.finish(result, for: clip.url, quality: quality) }
        }
    }
    private func finish(_ result: Result<URL, Error>, for clip: URL, quality: ClipOperations.StereoQuality) {
        stereoExports.remove(clip)
        switch result { case .success(let url): self.message = "Stereo copy saved"; selected = url; refresh(); case .failure(let error): self.clipErrors[clip] = ClipIssue(message: "Could not make stereo copy: \(error.localizedDescription)", retry: .stereo(quality)) }
    }
}
