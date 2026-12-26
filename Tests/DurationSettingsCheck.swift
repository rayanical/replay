import Foundation
import ScreenCaptureKit
@main struct DurationSettingsCheck {
 @MainActor static func main() async throws {
    UserDefaults.standard.removeObject(forKey: "bufferMode")
    UserDefaults.standard.removeObject(forKey: "audioCaptureDisabled")
    let model = ReplayModel.shared
    precondition(model.audioEnabled)
    precondition(model.bufferMode == .aac)
    model.setBufferMode(.flac)
    precondition(ReplayModel().bufferMode == .flac)
    for seconds in [30, 120, 300, 600] { model.quickSeconds = seconds; precondition(model.quickSeconds == seconds) }
    model.quickSeconds = 0; precondition(model.quickSeconds == 1)
    model.quickSeconds = 3601; precondition(model.quickSeconds == 3600)
    for minutes in [1, 15, 60] { model.minutes = minutes; precondition(model.minutes == minutes) }
    model.minutes = 0; precondition(model.minutes == 1)
    model.minutes = 61; precondition(model.minutes == 60)
    model.minutes = 15; model.quickSeconds = 120
    model.availableSeconds = 18
    precondition(model.selectedDuration == 18 && model.quickSeconds == 120)
    model.availableSeconds = 0
    model.quickSeconds = 30
    model.automaticallyTranscribe = false; model.setBufferMode(.pcm); model.setScreenEnabled(true)
    var attempts = 0
    var access = false
    model.hasScreenAccess = { access }
    model.beginScreenStream = { _ in
        attempts += 1
        if attempts == 1 { throw NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue) }
        if attempts == 2 { throw ReplayError.message("Display disconnected") }
    }
    model.isRunning = true
    model.checkScreenReplay()
    try await waitUntil { model.screenState == .needsAccess }
    let later = ProcessInfo.processInfo.systemUptime + 60
    model.checkScreenReplay(now: later)
    precondition(attempts == 1 && model.screenEnabled && model.isRunning && model.error == nil)
    access = true
    model.checkScreenReplay(now: later + 3)
    try await waitUntil { model.screenState == .unavailable("Display disconnected") }
    model.checkScreenReplay()
    precondition(attempts == 2)
    model.checkScreenReplay(now: later + 10)
    model.checkScreenReplay(now: later + 11)
    try await waitUntil { model.screenIsRecording }
    precondition(attempts == 3 && !model.screenUnavailable)
    model.failScreenReplayTest(ReplayError.message("Interrupted"))
    model.checkScreenReplay(now: later + 30)
    try await waitUntil { model.screenIsRecording }
    precondition(attempts == 4 && model.isRunning)
    let relaunched = ReplayModel()
    precondition(relaunched.screenEnabled && relaunched.minutes == 15 && relaunched.quickSeconds == 30)
    precondition(!relaunched.automaticallyTranscribe && relaunched.bufferMode == .pcm)
    model.failScreenReplayTest(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
    model.checkScreenReplay(now: later + 60)
    precondition(!model.screenEnabled && model.screenState == .off && model.isRunning)
    model.setScreenEnabled(true)
    model.setScreenEnabled(false)
    try await Task.sleep(for: .milliseconds(30))
    precondition(attempts == 4 && !ReplayModel().screenEnabled && !model.screenIsRecording)
    var pending: CheckedContinuation<Void, Never>?
    model.beginScreenStream = { _ in
        await withCheckedContinuation { pending = $0 }
    }
    model.setScreenEnabled(true)
    try await waitUntil { pending != nil }
    model.setScreenEnabled(false)
    pending?.resume()
    try await Task.sleep(for: .milliseconds(30))
    precondition(model.screenState == .off && !model.screenEnabled && model.isRunning)
    model.isRunning = false
    model.setAudioEnabled(false)
    model.start()
    precondition(!model.isRunning && !model.isStarting && !model.permissionNeeded)
    model.setScreenEnabled(true)
    model.beginScreenStream = { _ in attempts += 1 }
    model.start()
    try await waitUntil { model.screenIsRecording }
    precondition(model.screenOnly && !model.permissionNeeded && !ReplayModel().audioEnabled)
    model.failScreenReplayTest(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
    precondition(!model.isRunning && !model.screenEnabled && !model.audioEnabled)
    model.setAudioEnabled(true)
    precondition(!model.isRunning && ReplayModel().audioEnabled)
    print("Both disabled prevents startup, screen-only skips audio, Stop Sharing pauses, and toggles respect pause")
    print("Screen recovery follows permission and availability, honors Stop Sharing and cancels pending starts")
 }

 @MainActor static func waitUntil(_ ready: () -> Bool) async throws {
    for _ in 0..<200 {
        if ready() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    fatalError("Timed out waiting for screen replay state")
 }
}
