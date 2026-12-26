import Foundation
import AVFoundation
@main struct HybridBufferCheck {
 static func main() throws {
    let buffer = try HybridBuffer(mode: .flac, minutes: 1)
    let modes: [BufferMode] = [.flac, .pcm, .aac, .flac, .aac, .pcm]
    let n = 48_000
    for (idx, mode) in modes.enumerated() {
        try buffer.setMode(mode)
        let amplitude = Float(idx + 1) * 0.05
        let l = (0..<n).map { Float(sin(Double($0) * 2 * Double.pi * 440 / 48000)) * amplitude }
        let r = (0..<n).map { Float(sin(Double($0) * 2 * Double.pi * 660 / 48000)) * amplitude * 0.7 }
        let m = (0..<n).map { Float(sin(Double($0) * 2 * Double.pi * 1100 / 48000)) * amplitude * 0.4 }
        for _ in 0..<3 { try l.withUnsafeBufferPointer { l in try r.withUnsafeBufferPointer { r in try m.withUnsafeBufferPointer { m in try buffer.append(systemLeft:l.baseAddress!,systemRight:r.baseAddress!,microphone:m.baseAddress!,count:n) } } } }
    }
    let snap = try buffer.snapshot(minutes: 1)
    precondition(snap.validFrames == 18 * Int64(n), "wrong retained duration")
    // The snapshot must stay immutable while later capture changes and clears the store.
    try buffer.appendSilence(frames: n)
    try buffer.remove()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-hybrid-test-\(UUID()).m4a")
    defer { try? FileManager.default.removeItem(at:url) }
    try HybridBuffer.export(snapshot:snap,to:url)
    let file = try AVAudioFile(forReading:url,commonFormat:.pcmFormatFloat32,interleaved:false)
    precondition(file.length == snap.validFrames, "wrong exported duration: \(file.length)")
    let audio = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:4096)!
    for idx in modes.indices {
        file.framePosition = Int64(idx * 3 + 1) * Int64(n)
        try file.read(into:audio,frameCount:4096)
        let channels = audio.floatChannelData!
        let amplitude = Double(idx + 1) * 0.05
        let expected = [amplitude * 0.4, amplitude, amplitude * 0.7]
        for channel in 0..<3 {
            let rms = sqrt((0..<Int(audio.frameLength)).reduce(0.0) { $0 + Double(channels[channel][$1] * channels[channel][$1]) } / Double(audio.frameLength))
            precondition(abs(rms - expected[channel] / sqrt(2)) < 0.015, "incorrect channel or transition: \(idx) \(channel) \(rms)")
        }
    }
    // Switching immediately after a handful of samples must not lose the AAC tail.
    let short = try HybridBuffer(mode: .aac, minutes: 1)
    let ones = [Float](repeating: 0.1, count: 128)
    for (mode, frames) in [(BufferMode.aac, 1), (.flac, 33), (.pcm, 17), (.aac, 2), (.flac, 5)] {
        try short.setMode(mode)
        try ones.withUnsafeBufferPointer { p in try short.append(systemLeft:p.baseAddress!,systemRight:p.baseAddress!,microphone:p.baseAddress!,count:frames) }
    }
    let tiny = try short.snapshot(minutes: 1)
    precondition(tiny.validFrames == 58)
    let tinyURL = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-short-\(UUID()).m4a")
    defer { try? FileManager.default.removeItem(at:tinyURL) }
    try HybridBuffer.export(snapshot:tiny,to:tinyURL)
    let tinyFile = try AVAudioFile(forReading:tinyURL)
    precondition(tinyFile.length == 58)
    print("Mixed-mode history, AAC transitions, channel identity, concurrent snapshot, exact duration, and short boundaries passed")
 }
}
