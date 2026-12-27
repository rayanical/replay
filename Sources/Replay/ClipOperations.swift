import Foundation
import AVFoundation

/// Save through a private staging directory and never overwrite the original clip.
enum ClipOperations {
    private static func makeDestination(for source: URL, suffix: String) throws -> (directory: URL, staged: URL, final: URL) {
        let parent = source.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".timefold-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let name = source.deletingPathExtension().lastPathComponent
        let final = parent.appendingPathComponent("\(name) \(suffix) \(UUID().uuidString.prefix(6)).m4a")
        return (staging, staging.appendingPathComponent("clip.m4a"), final)
    }
    private static func finish(_ staged: URL, final: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        try FileManager.default.moveItem(at: staged, to: final)
    }
    static func trimAudio(_ source: URL, range: Range<Double>, to destination: URL) throws {
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = input.processingFormat
        let start = Int64((range.lowerBound * format.sampleRate).rounded())
        let end = Int64((range.upperBound * format.sampleRate).rounded())
        guard start >= 0, end <= input.length, end > start,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw ReplayError.message("Invalid audio selection.")
        }
        var settings = format.settings
        settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
        settings[AVEncoderBitRateKey] = 96_000 * Int(format.channelCount)
        let output = try AVAudioFile(forWriting: destination, settings: settings)
        input.framePosition = start
        var remaining = end - start
        while remaining > 0 {
            try Task.checkCancellation()
            try input.read(into: buffer, frameCount: AVAudioFrameCount(min(8192, remaining)))
            guard buffer.frameLength > 0 else { throw ReplayError.message("Audio ended before the selection.") }
            try output.write(from: buffer)
            remaining -= Int64(buffer.frameLength)
        }
    }

    enum StereoQuality: Int {
        case standard = 192_000
        case compact = 96_000
    }

    static func stereoCopy(of source: URL, quality: StereoQuality = .standard) throws -> URL {
        let destination = try makeDestination(for: source, suffix: quality == .compact ? "Compact Stereo" : "Stereo")
        defer { try? FileManager.default.removeItem(at: destination.directory) }
        try renderStereo(source, to: destination.staged, quality: quality)
        try finish(destination.staged, final: destination.final)
        return destination.final
    }
    private static func renderStereo(_ source: URL, to destination: URL, quality: StereoQuality) throws {
        let file = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.length > 0, let stereo = AVAudioFormat(standardFormatWithSampleRate: file.processingFormat.sampleRate, channels: 2) else { throw ReplayError.message("This clip has no audio.") }
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
        engine.mainMixerNode.outputVolume = 0.7
        try engine.enableManualRenderingMode(.offline, format: stereo, maximumFrameCount: 4096)
        try engine.start(); defer { engine.stop() }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: stereo.sampleRate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: quality.rawValue]
        let output = try AVAudioFile(forWriting: destination, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 4096)!
        player.scheduleFile(file, at: nil); player.play()
        var written: Int64 = 0, stalled = 0
        while written < file.length {
            let count = AVAudioFrameCount(min(4096, file.length - written))
            let result = try engine.renderOffline(count, to: buffer)
            if result == .cannotDoInCurrentContext || result == .insufficientDataFromInputNode { stalled += 1; if stalled < 100 { continue } }
            guard result == .success, buffer.frameLength > 0 else { throw ReplayError.message("Could not mix the clip into stereo.") }
            stalled = 0; try output.write(from: buffer); written += Int64(buffer.frameLength)
        }
    }
}

struct ExcerptRange {
    let audio: Range<Int64>
    let screen: [Range<Int64>] // Relative to the copy, preserving gaps.
    private static let rate: Int64 = 48_000

    init(match: Double, duration: Double, screen coverage: [Range<Double>]) {
        func frames(_ seconds: Double) -> Int64 { Int64((seconds * Double(Self.rate)).rounded()) }
        let total = frames(duration)
        let length = min(total, 30 * Self.rate)
        let start = min(max(0, frames(match) - length / 2), total - length)
        let end = start + length
        audio = start..<end
        screen = coverage.compactMap { interval in
            let lower = max(start, frames(interval.lowerBound))
            let upper = min(end, frames(interval.upperBound))
            return lower < upper ? (lower - start)..<(upper - start) : nil
        }
    }

    var preview: String {
        func label(_ frame: Int64) -> String {
            let seconds = Int((Double(frame) / Double(Self.rate)).rounded())
            return String(format: "%d:%02d", seconds / 60, seconds % 60)
        }
        func span(_ range: Range<Int64>) -> String { "\(label(range.lowerBound))–\(label(range.upperBound))" }
        let picture = screen.isEmpty ? "No screen" : "Screen in copy " + screen.map(span).joined(separator: ", ")
        return "\(span(audio)) · \(label(Int64(audio.count))) audio · \(picture)"
    }
}
