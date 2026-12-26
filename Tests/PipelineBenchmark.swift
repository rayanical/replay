import Foundation

@main struct PipelineBenchmark {
    static func main() throws {
        let engine = try CaptureEngine(minutes: 15) { message in fatalError(message) }
        try engine.configureTest(outputRate: 48_000, micRate: 48_000, systemStartNanos: 1_000_000_000, micStartNanos: 1_000_000_000)
        defer { engine.stopTest() }
        let samples = (0..<960).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48000)) * 0.2 }
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<5000 { engine.injectTest(system: samples, microphone: samples) }
        let duration = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        let snap = try engine.snapshotTest()
        print("100 seconds of synthetic two-channel audio in \(String(format: "%.3f", duration)) s; \(snap.epochs.count) history epochs")
    }
}
