import Foundation
import AVFoundation
import Synchronization

private final class FailureFlag { let failed = Atomic<Bool>(false) }
/// Explicit device test for the independent-input compatibility backend.
@main struct FallbackLiveCheck {
    static func main() throws {
        let flag = FailureFlag()
        let store = try HybridBuffer(mode: .flac, minutes: 1)
        let state = CaptureEngine.ResumeState(store: store, endHostNanoseconds: nil, preferIndependent: true)
        let engine = try CaptureEngine(minutes: 1) { _ in flag.failed.store(true, ordering: .releasing) }
        try engine.start(resuming: state)
        defer { _ = engine.stop() }
        guard !engine.usesSynchronizedInput else { throw ReplayError.message("Compatibility mode was not selected") }
        sleep(8)
        guard !flag.failed.load(ordering: .acquiring) else { throw ReplayError.message("Compatibility capture failed") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-fallback-live-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let done = DispatchSemaphore(value: 0)
        var result: Result<Void, Error>?
        engine.saveLast(minutes: 1, to: url) { result = $0; done.signal() }
        guard done.wait(timeout: .now() + 10) == .success else { throw ReplayError.message("Compatibility save timed out") }
        try result!.get()
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.channelCount == 3, file.length > 5 * 48_000 else { throw ReplayError.message("Compatibility clip is incomplete") }
        print("Compatibility backend saved \(file.length) frames at \(file.processingFormat.sampleRate) Hz")
    }
}
