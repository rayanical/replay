import AppKit
import Foundation

/// Uses real input devices but injects rate-change notifications without altering device settings.
@main struct LiveRecoveryCheck {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let model = ReplayModel.shared
        model.setScreenEnabled(false)
        model.start()
        defer { model.shutdown() }

        var prior: CaptureEngine?
        for cycle in 0...12 {
            let rapid = (5...10).contains(cycle)
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                if let engine = model.audioCaptureForTest, engine !== prior, model.isRunning,
                   engine.hasFreshAudio, rapid || (model.status == .recording && engine.availableSeconds > 0) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let engine = model.audioCaptureForTest, engine !== prior, model.isRunning,
                  engine.hasFreshAudio, engine.healthIssue() == nil else {
                fatalError("Cycle \(cycle) did not recover: \(model.error ?? model.status.rawValue)")
            }
            let before = engine.availableSeconds
            try await Task.sleep(for: .milliseconds(rapid ? 140 : 1250))
            precondition(model.previousSeconds == 0 && model.audioCaptureForTest === engine)
            precondition(rapid || engine.availableSeconds > before, "Capture stalled on cycle \(cycle)")
            print("Cycle \(cycle): \(engine.availableSeconds)s retained")
            prior = engine
            if cycle < 12 { precondition(engine.injectDeviceChangeTest()) }
        }
    }
}
