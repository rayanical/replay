import AVFoundation
import Accelerate

struct ReviewMedia {
    let asset: AVAsset
    let screen: Range<Double>?

    static func load(_ clip: SavedClip) async -> ReviewMedia {
        let primary = AVURLAsset(url: clip.url)
        if clip.screenOnly { return ReviewMedia(asset: primary, screen: 0..<clip.duration) }
        let audioOnly = ReviewMedia(asset: primary, screen: nil)
        guard let timing = CaptionFiles.readTiming(for: clip.url), timing.audioOffset < clip.duration else { return audioOnly }
        let movie = AVURLAsset(url: clip.movieURL)
        do {
            guard let sound = try await primary.loadTracks(withMediaType: .audio).first,
                  let picture = try await movie.loadTracks(withMediaType: .video).first else { return audioOnly }
            let composition = AVMutableComposition()
            guard let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { return audioOnly }
            let duration = try await primary.load(.duration)
            try audio.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: sound, at: .zero)
            let start = CMTime(seconds: timing.audioOffset, preferredTimescale: 48000)
            let range = try await picture.load(.timeRange)
            let length = min(range.duration, duration - start, CMTime(seconds: timing.duration, preferredTimescale: 48000))
            guard length > .zero else { return audioOnly }
            // The companion can carry its own audio. Only import its picture.
            try video.insertTimeRange(CMTimeRange(start: range.start, duration: length), of: picture, at: start)
            video.preferredTransform = try await picture.load(.preferredTransform)
            return ReviewMedia(asset: composition, screen: start.seconds..<(start + length).seconds)
        } catch { return audioOnly }
    }

    static func thumbnail(_ url: URL) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 144, height: 90)
        return try? await generator.image(at: .zero).image
    }

    static func waveform(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { return [] }
        let width = min(512, Int(file.length))
        var peaks = [Float](repeating: 0, count: width)
        while file.framePosition < file.length {
            try Task.checkCancellation()
            let start = file.framePosition
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            var offset = 0
            while offset < Int(buffer.frameLength) {
                let index = min(width - 1, Int(start + Int64(offset)) * width / Int(file.length))
                let end = min(Int(buffer.frameLength), ((index + 1) * Int(file.length) + width - 1) / width - Int(start))
                for channel in 0..<Int(buffer.format.channelCount) {
                    var peak: Float = 0
                    vDSP_maxmgv(channels[channel] + offset, 1, &peak, vDSP_Length(end - offset))
                    peaks[index] = max(peaks[index], peak)
                }
                offset = end
            }
        }
        return peaks
    }
}

extension TranscriptDocument {
    var reviewSentences: [TranscriptSegment] {
        segments.flatMap { segment -> [TranscriptSegment] in
            guard let words = segment.timings, !words.isEmpty,
                  words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) == segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            else { return [segment] }
            var result = [TranscriptSegment]()
            var start = 0
            for (index, word) in words.enumerated() {
                let last = word.text.trimmingCharacters(in: .whitespacesAndNewlines).last
                guard index == words.count - 1 || last.map({ ".?!。？！".contains($0) }) == true else { continue }
                let text = words[start...index].map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    result.append(TranscriptSegment(source: segment.source, start: words[start].start, end: word.end, text: text))
                }
                start = index + 1
            }
            return result.count > 1 ? result : [segment]
        }.sorted { $0.start < $1.start }
    }
}
