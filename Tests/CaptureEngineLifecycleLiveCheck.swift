import Foundation
import Dispatch
import Synchronization
private final class FailureFlag { let value = Atomic<Bool>(false) }

/// Explicit hardware stress test. It never plays audio or changes call controls.
@main struct CaptureEngineLifecycleLiveCheck {
    static func main() throws {
        let count = 12
        for iteration in 0..<count {
            let failure = FailureFlag()
            let engine = try CaptureEngine(minutes: 1) { _ in failure.value.store(true, ordering: .releasing) }
            try engine.start()
            guard engine.usesSynchronizedInput else { _ = engine.stop(); throw ReplayError.message("Synchronized backend unavailable") }
            usleep(300_000)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-lifecycle-\(UUID()).m4a")
            let completed = DispatchSemaphore(value: 0)
            var result: Result<Void, Error>?
            engine.saveLast(minutes: 1, to: url) { result = $0; completed.signal() }
            _ = engine.stop(preserveBuffer: true)
            guard !failure.value.load(ordering: .acquiring) else { throw ReplayError.message("Unexpected capture or device-listener failure") }
            guard completed.wait(timeout: .now() + 10) == .success, let result else { throw ReplayError.message("Concurrent save did not complete") }
            try result.get()
            try? FileManager.default.removeItem(at: url)
            _ = engine.stop()
            print("Lifecycle iteration \(iteration + 1)/\(count) passed")
        }
    }
}
