import Foundation
import AVFoundation

@main struct FallbackRateCheck {
    static func main() throws {
        var failure: String?
        let engine = try CaptureEngine(minutes: 1) { failure = $0 }
        try engine.configureTest(outputRate: 48_000, micRate: 44_100, systemStartNanos: 1_000_000_000, micStartNanos: 1_000_000_000, systemRate: 96_000)
        defer { engine.stopTest() }
        func tone(_ hz: Double, _ rate: Double, _ count: Int) -> [Float] {
            (0..<count).map { Float(sin(2 * Double.pi * hz * Double($0) / rate) * 0.2) }
        }
        let left = tone(400, 96_000, 9_600), right = tone(800, 96_000, 9_600), mic = tone(1200, 44_100, 4_410)
        for _ in 0..<50 { engine.injectTest(system: left, systemRight: right, microphone: mic) }
        precondition(failure == nil, failure ?? "Capture failed")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-rates-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try HybridBuffer.export(snapshot: engine.snapshotTest(), to: url)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        precondition(file.length > 4 * 48_000 && file.length < 5 * 48_000)
        file.framePosition = 48_000
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000)!
        try file.read(into: buffer)
        for (channel, frequency) in [(0,1200.0), (1,400.0), (2,800.0)] {
            var sine = 0.0, cosine = 0.0
            for i in 0..<Int(buffer.frameLength) {
                let phase = 2 * Double.pi * frequency * Double(i) / 48_000
                let sample = Double(buffer.floatChannelData![channel][i])
                sine += sample * sin(phase); cosine += sample * cos(phase)
            }
            let amplitude = hypot(sine, cosine) * 2 / Double(buffer.frameLength)
            print("96/44.1 kHz fallback channel \(channel) amplitude \(amplitude)")
            precondition(amplitude > 0.15, "Resampling must preserve each source")
        }
    }
}
