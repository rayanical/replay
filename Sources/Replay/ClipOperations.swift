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
