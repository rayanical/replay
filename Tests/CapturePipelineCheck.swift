import Foundation
import AVFoundation
import Darwin

@main struct CapturePipelineCheck {
    static func main() throws {
        setbuf(stdout, nil)
        var failure: String?
        let engine = try CaptureEngine(minutes: 1) { failure = $0 }
        try engine.configureTest(outputRate: 48_000, micRate: 44_100, systemStartNanos: 1_000_000_000, micStartNanos: 1_113_000_000)
        defer { engine.stopTest() }
        for block in 0..<100 {
            func tone(_ time: Double) -> Float { Float(sin(2.0 * Double.pi * 440.0 * time) * 0.3) }
            let system = (0..<4800).map { tone(Double(block * 4800 + $0) / 48000.0) }
            let mic = (0..<4410).map { tone(0.113 + Double(block * 4410 + $0) / 44100.0) }
            engine.injectTest(system: system, microphone: mic)
            precondition(failure == nil, failure ?? "capture failure")
        }
        let snapshot = try engine.snapshotTest()
        let timingURL = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-timing-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: timingURL) }
        let done = DispatchSemaphore(value: 0); var capturedHost: UInt64?; var capturedDuration: Double = 0; var saveError: Error?
        engine.saveLast(seconds: 60, to: timingURL, snapshotReady: { host, duration in capturedHost = host; capturedDuration = duration }) { result in if case .failure(let error) = result { saveError = error }; done.signal() }
        guard done.wait(timeout: .now() + 30) == .success, saveError == nil, let capturedHost else { fatalError("Audio snapshot timestamp unavailable") }
        let expectedHost = 1_113_000_000 + UInt64((Double(snapshot.end) / 48000 * 1_000_000_000).rounded())
        let difference = capturedHost > expectedHost ? capturedHost - expectedHost : expectedHost - capturedHost
        precondition(difference < 2_000_000 && abs(capturedDuration - Double(snapshot.validFrames) / 48000) < 0.002, "Audio snapshot timing does not match its buffered frames")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-pipeline-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try HybridBuffer.export(snapshot: snapshot, to: url)
        let reader = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        precondition(reader.length > 9 * 48_000 && reader.length < 10 * 48_000)
        reader.framePosition = 48_000
        let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 48_000)!
        try reader.read(into: buffer)
        let left = buffer.floatChannelData![1], right = buffer.floatChannelData![0]
        var best = -1.0, bestLag = 0
        for lag in -48...48 {
            var lr = 0.0, ll = 0.0, rr = 0.0
            for i in 128..<(Int(buffer.frameLength) - 128) {
                let l = Double(left[i]), r = Double(right[i + lag]); lr += l*r; ll += l*l; rr += r*r
            }
            let correlation = lr / sqrt(ll * rr)
            if correlation > best { best = correlation; bestLag = lag }
        }
        print("Pipeline frames: \(reader.length), best correlation: \(best), lag: \(bestLag) samples")
        precondition(best > 0.95 && abs(bestLag) < 64, "Sources must remain synchronized within 1.4 ms")
    }
}
