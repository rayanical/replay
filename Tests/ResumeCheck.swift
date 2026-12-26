import Foundation
import AVFoundation

@main struct ResumeCheck {
    static func main() throws {
        var failure: String?
        let first = try CaptureEngine(minutes: 1) { failure = $0 }
        try first.configureTest(outputRate: 48_000, micRate: 48_000, systemStartNanos: 1_000_000_000, micStartNanos: 1_000_000_000)
        let samples = (0..<4800).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48000)) * 0.2 }
        precondition(!first.hasFreshAudio)
        for _ in 0..<20 { first.injectTest(system: samples, microphone: samples) }
        precondition(first.hasFreshAudio)
        _ = first.stop(preserveBuffer: true)
        guard let state = first.detachResumeState() else { fatalError("No history to resume") }
        let second = try CaptureEngine(minutes: 1) { failure = $0 }
        try second.configureTest(outputRate: 48_000, micRate: 48_000, systemStartNanos: 4_000_000_000, micStartNanos: 4_000_000_000, resuming: state)
        defer { second.stopTest() }
        precondition(!second.hasFreshAudio, "Preserved history is not fresh audio")
        for _ in 0..<20 { second.injectTest(system: samples, microphone: samples) }
        precondition(second.hasFreshAudio)
        precondition(failure == nil, failure ?? "Recovery failed")
        let historyReady = DispatchSemaphore(value: 0)
        second.readHistory { history in
            precondition(history.gaps.count == 1 && abs(history.gaps[0].upperBound - 4) < 0.001)
            historyReady.signal()
        }
        precondition(historyReady.wait(timeout: .now() + 2) == .success)
        let snapshot = try second.snapshotTest()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-resume-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        var progress: [Double] = []
        try HybridBuffer.export(snapshot: snapshot, to: url) { progress.append($0) }
        precondition(progress.first == 0 && progress.last == 1 && zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 })
        let reader = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 4800)!
        func rms(_ time: Double) throws -> Double {
            reader.framePosition = Int64(time * 48000)
            try reader.read(into: buffer)
            let data = buffer.floatChannelData![1]
            var sum = 0.0
            for i in 0..<Int(buffer.frameLength) { sum += Double(data[i] * data[i]) }
            return sqrt(sum / Double(buffer.frameLength))
        }
        let before = try rms(0.5), gap = try rms(2.4), after = try rms(3.4)
        print("Recovery timeline frames \(reader.length), before/gap/after RMS \(before)/\(gap)/\(after)")
        precondition(reader.length > 4 * 48000 && before > 0.1 && gap < 0.005 && after > 0.1, "Recovery must preserve history and represent the interruption as silence")
        // An excessively long gap must leave the prior history untouched.
        _ = second.stop(preserveBuffer: true)
        guard let oldState = second.detachResumeState() else { fatalError("Missing resumed history") }
        let end = oldState.endHostNanoseconds
        let third = try CaptureEngine(minutes: 1) { failure = $0 }
        try third.configureTest(outputRate: 48_000, micRate: 48_000, systemStartNanos: 100_000_000_000, micStartNanos: 100_000_000_000, resuming: oldState)
        third.injectTest(system: samples, microphone: samples)
        precondition(failure != nil, "Long interruption must be reported")
        _ = third.stop(preserveBuffer: true)
        guard let preserved = third.detachResumeState() else { fatalError("Long interruption lost history") }
        precondition(preserved.endHostNanoseconds == end, "Failed resume must not advance the prior timeline")
        let preservedSnapshot = try preserved.store.snapshot(minutes: 1)
        precondition(preservedSnapshot.validFrames == snapshot.validFrames, "Failed resume must retain the prior audio")
        try preserved.store.remove()
    }
}
