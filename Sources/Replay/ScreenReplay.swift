import Foundation
import AVFoundation
import ScreenCaptureKit
import CoreGraphics
import CoreMedia

enum ScreenReplayError: LocalizedError, Equatable {
    case lowDiskSpace
    case exclusionUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .lowDiskSpace:
            return "Not enough free disk space for screen replay. Free space and retry."
        case .exclusionUnavailable(let detail):
            return "Could not enforce app exclusions (\(detail))."
        }
    }
}

/// A video-only, disk-backed rolling buffer. The audio recorder remains separate.
final class ScreenReplay: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let sessionID = UUID()
    static let bitRate = 1_500_000
    static let minimumFreeDiskBytes: Int64 = 512_000_000
    fileprivate struct Segment { let url: URL; let start: Double; let end: Double }
    struct Snapshot {
        let directory: URL
        fileprivate let segments: [Segment]
        let audioStart: Double
        let audioEnd: Double
        var intervals: [Range<Double>] { segments.map { $0.start..<$0.end } }
        var captionOffset: Double { max(audioStart, segments.first?.start ?? audioEnd) - audioStart }
        var captionDuration: Double { max(0, min(audioEnd, segments.last?.end ?? audioStart) - max(audioStart, segments.first?.start ?? audioEnd)) }
    }
    private struct Writer {
        let writer: AVAssetWriter
        let input: AVAssetWriterInput
        let url: URL
        let start: Double
        var last: CMSampleBuffer
        var lastTime: Double
    }
    private let queue = DispatchQueue(label: "Replay.screen.writer", qos: .utility)
    private var stream: SCStream?
    private var timer: DispatchSourceTimer?
    private var writer: Writer?
    private var segments: [Segment] = []
    private var pendingFinishes = 0
    private var finishWaiters: [() -> Void] = []
    private var retention: TimeInterval
    private var stopping = false
    private var width = 0, height = 0
    private var excludedBundleIDs: Set<String>
    private var filterRevision: UInt64 = 0
    private var streamStarted = false
    private var filterUpdating = false
    private var filterChain: Task<Void, Never>?
    private let onError: (Error) -> Void
    private let directory: URL
    var sessionDirectory: URL { directory }
    static var storageRoot: URL { root }
    private static let root: URL = {
        #if REPLAY_TESTING
        if let path = ProcessInfo.processInfo.environment["REPLAY_TEST_SCREEN_DIRECTORY"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Replay/ScreenReplay", isDirectory: true)
    }()

    init(minutes: Int, excludedBundleIDs: Set<String> = [], onError: @escaping (Error) -> Void) throws {
        retention = Double(max(1, min(minutes, 60)) * 60)
        self.excludedBundleIDs = Set(excludedBundleIDs.compactMap { ScreenExclusions.normalized($0) })
        self.onError = onError
        directory = Self.root.appendingPathComponent("session-" + UUID().uuidString, isDirectory: true)
        super.init()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
    /// Only remove directories created by this app; called before a new session exists.
    static func clearAbandoned() throws {
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) where url.lastPathComponent.hasPrefix("session-") || url.lastPathComponent.hasPrefix("export-") {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            try FileManager.default.removeItem(at: url)
        }
    }
    func start() async throws {
        let (startRevision, excluded) = queue.sync { (self.filterRevision, self.excludedBundleIDs) }
        let (display, filter) = try await buildDisplayFilter(excludedBundleIDs: excluded)
        let scale = min(1.0, min(1920.0 / Double(display.width), 1080.0 / Double(display.height)))
        width = max(2, Int(Double(display.width) * scale) & ~1)
        height = max(2, Int(Double(display.height) * scale) & ~1)
        let config = SCStreamConfiguration()
        config.width = width; config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.queueDepth = 4; config.showsCursor = true; config.capturesAudio = false
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        let accepted = queue.sync { () -> Bool in
            guard !self.stopping else { return false }
            self.stream = stream
            if self.filterRevision != startRevision { self.filterUpdating = true }
            return true
        }
        guard accepted else { throw CancellationError() }
        try await stream.startCapture()
        let needsRefresh = queue.sync { () -> Set<String>? in
            guard !self.stopping else { return nil }
            self.streamStarted = true
            return self.filterRevision != startRevision ? self.excludedBundleIDs : nil
        }
        if let latestExcluded = needsRefresh {
            try await updateExcludedApps(latestExcluded)
        }
        queue.async { [weak self] in
            guard let self, !self.stopping else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 5, repeating: 5)
            timer.setEventHandler { [weak self] in self?.rotate() }
            self.timer = timer; timer.resume()
        }
    }

    func updateExcludedApps(_ bundleIDs: Set<String>) async throws {
        let normalized = Set(bundleIDs.compactMap { ScreenExclusions.normalized($0) })
        let state = queue.sync { () -> (revision: UInt64, stream: SCStream?, previous: Task<Void, Never>?) in
            self.excludedBundleIDs = normalized
            self.filterRevision &+= 1
            guard !self.stopping, self.streamStarted, let stream = self.stream else {
                return (self.filterRevision, nil, nil)
            }
            self.filterUpdating = true
            return (self.filterRevision, stream, self.filterChain)
        }
        guard let activeStream = state.stream else { return }
        var caughtError: Error?
        let task = Task {
            await state.previous?.value
            let stillCurrent = self.queue.sync { !self.stopping && self.filterRevision == state.revision }
            guard stillCurrent else { return }
            do {
                let (_, filter) = try await self.buildDisplayFilter(excludedBundleIDs: normalized)
                let shouldApply = self.queue.sync { !self.stopping && self.filterRevision == state.revision }
                guard shouldApply else { return }
                try await activeStream.updateContentFilter(filter)
                self.queue.sync {
                    if self.filterRevision == state.revision { self.filterUpdating = false }
                }
            } catch {
                let isCurrent = self.queue.sync { !self.stopping && self.filterRevision == state.revision }
                guard isCurrent else { return }
                let ns = error as NSError
                let finalError: Error
                if error is ScreenReplayError || (ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.Code.userDeclined.rawValue) {
                    finalError = error
                } else {
                    finalError = ScreenReplayError.exclusionUnavailable(error.localizedDescription)
                }
                caughtError = finalError
                self.queue.async { self.fail(finalError) }
            }
        }
        queue.sync { self.filterChain = task }
        await task.value
        if let caughtError { throw caughtError }
    }

    private func buildDisplayFilter(excludedBundleIDs: Set<String>) async throws -> (SCDisplay, SCContentFilter) {
        var lastMissing: [RunningAppIdentity] = []
        for attempt in 0..<2 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let main = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == main }) ?? content.displays.first else {
                throw ReplayError.message("No display is available for screen replay.")
            }
            if excludedBundleIDs.isEmpty {
                return (display, SCContentFilter(display: display, excludingWindows: []))
            }
            let running = ScreenExclusions.runningApps()
            let shareablePIDs = Set(content.applications.map(\.processID))
            let missing = ScreenExclusions.missingRunningApps(excluded: excludedBundleIDs, running: running, shareablePIDs: shareablePIDs)
            if missing.isEmpty {
                let excluded = content.applications.filter {
                    guard let id = ScreenExclusions.normalized($0.bundleIdentifier) else { return false }
                    return excludedBundleIDs.contains(id)
                }
                return (display, SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: []))
            }
            lastMissing = missing
            if attempt == 0 {
                try await Task.sleep(for: .milliseconds(120))
            }
        }
        let list = Set(lastMissing.map(\.bundleIdentifier)).sorted().joined(separator: ", ")
        throw ScreenReplayError.exclusionUnavailable("missing from display list: \(list)")
    }
    func setRetention(minutes: Int) { queue.async { self.retention = Double(max(1, min(60, minutes)) * 60); self.evict(now: Self.hostTime()) } }
    func freeze() { stop(keepingHistory: true) }

    func stop(keepingHistory: Bool = false, completion: (() -> Void)? = nil) {
        queue.async {
            let stream = self.stream; self.stream = nil
            self.stopping = true; self.timer?.cancel(); self.timer = nil; self.rotate()
            self.afterFinishes {
                do { if !keepingHistory && FileManager.default.fileExists(atPath: self.directory.path) { try FileManager.default.removeItem(at: self.directory) } }
                catch { self.onError(error) }
                completion?()
            }
            if let stream { Task { try? await stream.stopCapture() } }
        }
    }
    func stopAndWait() {
        let finished = DispatchSemaphore(value: 0)
        stop { finished.signal() }
        if finished.wait(timeout: .now() + 10) == .timedOut { try? FileManager.default.removeItem(at: directory) }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) { queue.async { self.fail(error) } }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        acceptVideo(sampleBuffer)
    }
    static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let raw = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) else {
            return true
        }
        guard let list = raw as? [NSDictionary], let first = list.first else {
            return false
        }
        guard let value = first[SCStreamFrameInfo.status.rawValue] else {
            return true
        }
        guard let number = value as? NSNumber,
              let status = SCFrameStatus(rawValue: number.intValue) else {
            return false
        }
        return status == .complete
    }

    private func acceptVideo(_ sampleBuffer: CMSampleBuffer) {
        guard !stopping, !filterUpdating, Self.isCompleteFrame(sampleBuffer), CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer), CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard time.isFinite else { return }
        do {
            if writer == nil {
                let initial = try makeWriter(sampleBuffer, time: time); writer = initial
                guard initial.input.append(sampleBuffer) else { throw initial.writer.error ?? ReplayError.message("Could not encode screen video.") }
                return
            }
            guard var current = writer, time > current.lastTime else { return }
            if current.input.isReadyForMoreMediaData {
                guard current.input.append(sampleBuffer) else { throw current.writer.error ?? ReplayError.message("Could not encode screen video.") }
                current.last = sampleBuffer; current.lastTime = time; writer = current
            }
        } catch { fail(error) }
    }
    #if REPLAY_TESTING
    func configureTest(width: Int, height: Int) { self.width = width; self.height = height }
    func feedTest(_ buffer: CMSampleBuffer) { queue.sync { self.acceptVideo(buffer) } }
    func rotateTest(at time: Double) { queue.sync { self.rotate(at: time) } }
    func existsTest() -> Bool { FileManager.default.fileExists(atPath: directory.path) }
    func bytesTest() -> Int64 { queue.sync { ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []).reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) } } }
    #endif
    private func makeWriter(_ sample: CMSampleBuffer, time: Double) throws -> Writer {
        let url = directory.appendingPathComponent(UUID().uuidString + ".mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: Self.bitRate, AVVideoMaxKeyFrameIntervalKey: 30, AVVideoAllowFrameReorderingKey: false]]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw ReplayError.message("Screen video encoder unavailable.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? ReplayError.message("Could not start screen recording.") }
        writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sample))
        return Writer(writer: writer, input: input, url: url, start: time, last: sample, lastTime: time)
    }
    private static func hostTime() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    private func rotate(at time: Double? = nil) {
        guard let current = writer else { evict(now: Self.hostTime()); return }
        guard pendingFinishes < 3 else { fail(ReplayError.message("Screen storage is too slow to keep up.")); return }
        if let available = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, available < Self.minimumFreeDiskBytes { fail(ScreenReplayError.lowDiskSpace); return }
        writer = nil
        let end = max(current.lastTime + 1.0 / 15.0, time ?? Self.hostTime())
        // Repeat the final frame at the segment end, so a static screen remains visible.
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 15), presentationTimeStamp: CMTime(seconds: end - 1.0 / 15.0, preferredTimescale: 1_000_000), decodeTimeStamp: .invalid)
        var repeated: CMSampleBuffer?
        if timing.presentationTimeStamp.seconds > current.lastTime, CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: current.last, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &repeated) == noErr, let repeated, current.input.isReadyForMoreMediaData { _ = current.input.append(repeated) }
        current.input.markAsFinished(); current.writer.endSession(atSourceTime: CMTime(seconds: end, preferredTimescale: 1_000_000))
        pendingFinishes += 1
        if !stopping {
            var nextTiming = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 15), presentationTimeStamp: CMTime(seconds: end, preferredTimescale: 1_000_000), decodeTimeStamp: .invalid)
            var nextFrame: CMSampleBuffer?
            if CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: current.last, sampleTimingEntryCount: 1, sampleTimingArray: &nextTiming, sampleBufferOut: &nextFrame) == noErr, let nextFrame {
                do {
                    let next = try makeWriter(nextFrame, time: end)
                    writer = next
                    guard next.input.append(nextFrame) else { throw next.writer.error ?? ReplayError.message("Could not continue screen video.") }
                    writer = next
                } catch { fail(error) }
            }
        }
        current.writer.finishWriting { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.pendingFinishes -= 1
                if current.writer.status == .completed { self.segments.append(Segment(url: current.url, start: current.start, end: end)); self.segments.sort { $0.start < $1.start }; self.evict(now: end) }
                else { try? FileManager.default.removeItem(at: current.url); self.fail(current.writer.error ?? ReplayError.message("Could not finish screen video.")) }
                if self.pendingFinishes == 0 { let waiters = self.finishWaiters; self.finishWaiters.removeAll(); waiters.forEach { $0() } }
            }
        }
    }
    private func afterFinishes(_ work: @escaping () -> Void) { if pendingFinishes == 0 { work() } else { finishWaiters.append(work) } }
    private func evict(now: Double) {
        while let first = segments.first, first.end < now - retention - 5 {
            do { try FileManager.default.removeItem(at: first.url); segments.removeFirst() }
            catch { fail(error); break }
        }
    }
    private func fail(_ error: Error) {
        guard !stopping else { return }
        stopping = true; timer?.cancel(); timer = nil
        if let current = writer { current.writer.cancelWriting(); try? FileManager.default.removeItem(at: current.url); writer = nil }
        let oldStream = stream; stream = nil
        afterFinishes { try? FileManager.default.removeItem(at: self.directory) }
        onError(error)
        if let oldStream { Task { try? await oldStream.stopCapture() } }
    }
    func readCoverage(_ completion: @escaping ([Range<Double>]) -> Void) {
        queue.async {
            self.afterFinishes {
                var intervals = self.segments.map { $0.start..<$0.end }
                if let active = self.writer, active.writer.status == .writing {
                    // Rotation extends static displays through the current host time.
                    intervals.append(active.start..<max(active.lastTime + 1.0 / 15, Self.hostTime()))
                }
                completion(intervals)
            }
        }
    }

    /// Freeze completed segments using hard links so normal retention can continue.
    func snapshot(audioEnd: Double, duration: Double, completion: @escaping (Result<Snapshot, Error>) -> Void) {
        queue.async {
            if !self.stopping { self.rotate() }
            self.afterFinishes {
                do {
                    let start = audioEnd - duration
                    let selected = self.segments.filter { $0.end > start && $0.start < audioEnd }
                    guard !selected.isEmpty else { throw ReplayError.message("No screen history was available for this clip.") }
                    let staging = self.directory.deletingLastPathComponent().appendingPathComponent("export-" + UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    do {
                        let linked = try selected.map { item -> Segment in
                            let target = staging.appendingPathComponent(item.url.lastPathComponent)
                            try FileManager.default.linkItem(at: item.url, to: target)
                            return Segment(url: target, start: item.start, end: item.end)
                        }
                        completion(.success(Snapshot(directory: staging, segments: linked, audioStart: start, audioEnd: audioEnd)))
                    } catch { try? FileManager.default.removeItem(at: staging); throw error }
                } catch { completion(.failure(error)) }
            }
        }
    }
    static func export(_ snapshot: Snapshot, audio: URL?, destination: URL) async throws {
        defer { try? FileManager.default.removeItem(at: snapshot.directory) }
        let start = max(snapshot.audioStart, snapshot.segments.first!.start)
        let end = min(snapshot.audioEnd, snapshot.segments.last!.end)
        guard end - start > 0.1 else { throw ReplayError.message("Screen history is too short to save.") }
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw ReplayError.message("Could not prepare screen clip.") }
        for segment in snapshot.segments {
            let from = max(start, segment.start), to = min(end, segment.end)
            guard to > from else { continue }
            let asset = AVURLAsset(url: segment.url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ReplayError.message("A screen segment is incomplete.") }
            let assetDuration = try await asset.load(.duration).seconds
            let offset = max(0, from - segment.start), length = min(to - from, max(0, assetDuration - offset))
            guard length > 0 else { continue }
            try video.insertTimeRange(CMTimeRange(start: CMTime(seconds: offset, preferredTimescale: 48000), duration: CMTime(seconds: length, preferredTimescale: 48000)), of: track, at: CMTime(seconds: from - start, preferredTimescale: 48000))
        }
        if let audio {
            guard let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw ReplayError.message("Could not prepare the audio track.")
            }
            let asset = AVURLAsset(url: audio)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw ReplayError.message("Saved clip has no audio track.") }
            try audioTrack.insertTimeRange(CMTimeRange(start: CMTime(seconds: start - snapshot.audioStart, preferredTimescale: 48000), duration: CMTime(seconds: end - start, preferredTimescale: 48000)), of: track, at: .zero)
        }
        guard !FileManager.default.fileExists(atPath: destination.path), let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { throw ReplayError.message("Could not prepare screen clip export.") }
        let temp = snapshot.directory.appendingPathComponent("clip.mov")
        try await exporter.export(to: temp, as: .mov)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        try FileManager.default.moveItem(at: temp, to: destination)
    }
}
