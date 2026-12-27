import Foundation
import AVFoundation
import Dispatch

@main struct FailureRecoveryCheck {
    static func main() throws {
        for mode in [BufferMode.aac, .pcm, .flac] {
            func endAfterSwitch(lateFrames: Int) throws -> UInt64 {
                let engine = try CaptureEngine(minutes: 1, mode: mode) { _ in }
                try engine.configureTest(outputRate: 48_000, micRate: 48_000, systemStartNanos: 1_000_000_000, micStartNanos: 1_000_000_000)
                let samples = [Float](repeating: 0.1, count: 4800)
                for _ in 0..<20 { engine.injectTest(system: samples, microphone: samples) }
                let tail = Array(samples.prefix(960))
                engine.injectTest(system: tail, microphone: tail)
                engine.injectFailureTest()
                if lateFrames > 0 {
                    engine.injectTest(system: Array(samples.prefix(lateFrames * 3)), microphone: Array(samples.prefix(lateFrames)))
                }
                engine.stop(preserveBuffer: true)
                guard let state = engine.detachResumeState(), let end = state.endHostNanoseconds else { fatalError("Lost history") }
                try state.store.remove()
                return end
            }
            let clean = try endAfterSwitch(lateFrames: 0)
            for frames in [80, 320, 1600] {
                let end = try endAfterSwitch(lateFrames: frames)
                precondition(end == clean, "Late 16 kHz frames advanced \(mode) by \(end - clean) ns")
            }
        }
        var failure: String?
        let engine = try CaptureEngine(minutes: 1) { failure = $0 }
        try engine.configureTest(outputRate: 48_000, micRate: 48_000, systemStartNanos: 1_000_000_000, micStartNanos: 1_000_000_000)
        let samples = (0..<4800).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48000)) * 0.2 }
        for _ in 0..<20 { engine.injectTest(system: samples, microphone: samples) }
        engine.injectTest(system: [Float](repeating: 0, count: 262_145), microphone: samples)
        precondition(failure != nil, "Overflow must be reported")
        _ = engine.stop(preserveBuffer: true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replay-frozen-\(UUID()).m4a")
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
