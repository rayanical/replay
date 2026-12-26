import Foundation
import AVFoundation
import Dispatch

@main struct FailureRecoveryCheck {
    static func main() throws {
        var failure: String?
        let engine = try CaptureEngine(minutes: 1) { failure = $0 }
        try engine.configureTest(outputRate: 48_000, micRate: 48_000, systemStartNanos: 1_000_000_000, micStartNanos: 1_000_000_000)
        let samples = (0..<4800).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48000)) * 0.2 }
        for _ in 0..<20 { engine.injectTest(system: samples, microphone: samples) }
        engine.injectTest(system: [Float](repeating: 0, count: 262_145), microphone: samples)
        precondition(failure != nil, "Overflow must be reported")
        _ = engine.stop(preserveBuffer: true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-frozen-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url); _ = engine.stop() }
        let done = DispatchSemaphore(value: 0)
        var result: Result<Void, Error>?
        engine.saveLast(minutes: 1, to: url) { result = $0; done.signal() }
        precondition(done.wait(timeout: .now() + 10) == .success, "Frozen export timed out")
        try result!.get()
        let file = try AVAudioFile(forReading: url)
        precondition(file.length > 48000, "Failure must preserve prior valid audio")
        print("Overflow reports failure and preserves \(file.length) frames for export")
    }
}
