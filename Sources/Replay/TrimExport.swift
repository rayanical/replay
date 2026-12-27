import AVFoundation

extension ClipOperations {
    static func trim(_ clip: SavedClip, range: Range<Double>) async throws -> URL {
        guard range.lowerBound >= 0, range.upperBound <= clip.duration, !range.isEmpty else {
            throw ReplayError.message("Choose a valid selection.")
        }
        let fm = FileManager.default
        let parent = clip.url.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".timefold-edit-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let name = clip.url.deletingPathExtension().lastPathComponent + " Trim \(UUID().uuidString.prefix(6))"
        let primary = staging.appendingPathComponent(name).appendingPathExtension(clip.url.pathExtension)
        if !clip.screenOnly {
            try trimAudio(clip.url, range: range, to: primary)
            if let document = TranscriptFiles.read(clip.url) {
                let copy = document.trimmed(to: range)
                if !copy.segments.isEmpty { try TranscriptFiles.write(copy, for: primary) }
            }
        }
        if clip.hasScreen {
            guard let screen = await ReviewMedia.load(clip).screen else {
                throw ReplayError.message("Screen timing is unavailable. Could not trim this recording.")
            }
            let start = max(screen.lowerBound, range.lowerBound)
            let end = min(screen.upperBound, range.upperBound)
            if end > start {
                let movie = clip.screenOnly ? primary : primary.appendingPathExtension("mov")
                let offset = start - range.lowerBound
                try await trimMovie(clip.movieURL, start: start - screen.lowerBound, duration: end - start,
                                    sound: clip.screenOnly ? nil : primary, offset: offset, to: movie)
                if !clip.screenOnly {
                    try CaptionFiles.writeTiming(.init(version: 1, audioOffset: offset, duration: end - start), for: primary)
                    try CaptionFiles.synchronize(for: primary)
                }
            }
        }

        // Publish the primary last so the library never sees a half-built clip.
        let files = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        var moved: [URL] = []
        do {
            for file in files.filter({ $0.lastPathComponent != primary.lastPathComponent }) + [primary] {
                try Task.checkCancellation()
                let target = parent.appendingPathComponent(file.lastPathComponent)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                try fm.moveItem(at: file, to: target)
                moved.append(target)
            }
            return parent.appendingPathComponent(primary.lastPathComponent)
        } catch {
            for file in moved { try? fm.removeItem(at: file) }
            throw error
        }
    }

    private static func trimMovie(_ source: URL, start: Double, duration: Double,
                                  sound: URL?, offset: Double, to destination: URL) async throws {
        func time(_ value: Double) -> CMTime { CMTime(seconds: value, preferredTimescale: 48_000) }
        let movie = AVURLAsset(url: source)
        let composition = AVMutableComposition()
        guard let picture = try await movie.loadTracks(withMediaType: .video).first,
              let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw ReplayError.message("Missing screen track.") }
        let origin = try await picture.load(.timeRange).start
        try video.insertTimeRange(CMTimeRange(start: origin + time(start), duration: time(duration)), of: picture, at: .zero)
        video.preferredTransform = try await picture.load(.preferredTransform)
        if let sound {
            let asset = AVURLAsset(url: sound)
            guard let audio = try await asset.loadTracks(withMediaType: .audio).first,
                  let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw ReplayError.message("Missing audio track.") }
            try track.insertTimeRange(CMTimeRange(start: time(offset), duration: time(duration)), of: audio, at: .zero)
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)
        else { throw ReplayError.message("Could not prepare the screen copy.") }
        try await export.export(to: destination, as: .mov)
    }
}

extension TranscriptDocument {
    func trimmed(to range: Range<Double>) -> TranscriptDocument {
        let start = range.lowerBound
        let selected = segments.compactMap { segment -> TranscriptSegment? in
            if let words = segment.timings, !words.isEmpty {
                let kept = words.filter { $0.start >= start && $0.end <= range.upperBound && $0.end > $0.start }
                    .map { TimedText(start: $0.start - start, end: $0.end - start, text: $0.text) }
                guard let first = kept.first, let last = kept.last else { return nil }
                return TranscriptSegment(source: segment.source, start: first.start, end: last.end,
                                         text: kept.map(\.text).joined(), timings: kept)
            }
            guard segment.start >= start, segment.end <= range.upperBound else { return nil }
            return TranscriptSegment(source: segment.source, start: segment.start - start,
                                     end: segment.end - start, text: segment.text)
        }
        return TranscriptDocument(version: version, engine: engine, created: Date(), segments: selected)
    }
}
