import Foundation
import AVFoundation
import Synchronization

private final class Flag { let value = Atomic<Bool>(false) }
/// Exercises a registered device-change listener and a real-device reconnect.
@main struct DeviceChangeLiveCheck {
    static func main() throws {
        let firstFailure = Flag()
        let first = try CaptureEngine(minutes: 1) { _ in firstFailure.value.store(true, ordering: .releasing) }
        try first.start()
        guard first.usesSynchronizedInput else { _ = first.stop(); throw ReplayError.message("Shared-clock backend unavailable") }
        sleep(3)
        let count = first.deviceListenerCountTest
        guard count > 0, first.injectDeviceChangeTest(), firstFailure.value.load(ordering: .acquiring) else {
            _ = first.stop(); throw ReplayError.message("Device-change listener did not signal")
        }
        _ = first.stop(preserveBuffer: true)
        guard let state = first.detachResumeState() else { throw ReplayError.message("Device change lost the buffer") }
        let secondFailure = Flag()
        let second = try CaptureEngine(minutes: 1) { _ in secondFailure.value.store(true, ordering: .releasing) }
        try second.start(resuming: state)
        defer { _ = second.stop() }
        sleep(4)
        guard !secondFailure.value.load(ordering: .acquiring) else { throw ReplayError.message("Reconnect failed") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-device-change-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let done = DispatchSemaphore(value: 0)
        var result: Result<Void, Error>?
        second.saveLast(minutes: 1, to: url) { result = $0; done.signal() }
        guard done.wait(timeout: .now() + 10) == .success else { throw ReplayError.message("Save timed out") }
        try result!.get()
        let file = try AVAudioFile(forReading: url)
        guard file.length > 5 * 48_000, file.processingFormat.channelCount == 3 else { throw ReplayError.message("Reconnected clip is incomplete") }
        print("\(count) device listeners registered; injected sample-rate event reconnected and saved \(file.length) frames")
    }
}
