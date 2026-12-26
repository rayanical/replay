import Foundation
import AVFoundation
import AppKit
import ServiceManagement
import Combine
import Synchronization

private final class StartCancellation { let cancelled = Atomic<Bool>(false) }
private final class ScreenSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<ScreenReplay.Snapshot, Error>?
    func set(_ result: Result<ScreenReplay.Snapshot, Error>) { lock.lock(); self.result = result; lock.unlock() }
    func get() -> Result<ScreenReplay.Snapshot, Error>? { lock.lock(); defer { lock.unlock() }; return result }
}

final class ReplayModel: ObservableObject {
    static let shared = ReplayModel()
    @Published var isRunning = false
    @Published var isStarting = false
    @Published var isSaving = false
    @Published private(set) var screenEnabled = UserDefaults.standard.bool(forKey: "screenReplayEnabled")
    @Published var screenFormat = ScreenReplay.Format(rawValue: UserDefaults.standard.string(forKey: "screenFormat") ?? "") ?? .h264 {
        didSet { UserDefaults.standard.set(screenFormat.rawValue, forKey: "screenFormat") }
    }
    @Published private(set) var screenStarting = false
    @Published private(set) var screenStatus: String?
    var screenIsRecording: Bool { screenReplay != nil && !screenStarting && isRunning }
    @Published var automaticallyTranscribe = UserDefaults.standard.object(forKey: "automaticallyTranscribe") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automaticallyTranscribe, forKey: "automaticallyTranscribe") }
    }
    @Published private(set) var isChangingMode = false
    @Published private(set) var bufferMode: BufferMode = BufferMode(rawValue: UserDefaults.standard.string(forKey: "bufferMode") ?? "") ?? .flac
    @Published var availableSeconds = 0
    @Published var hasFrozenHistory = false
    @Published var isFreezing = false
    @Published var interruptionNotice: String?
    @Published var compatibilityTiming = false
    @Published var status = "Paused"
    @Published var error: String?
    @Published var lastSaved: URL?
    @Published private(set) var justSaved = false
    @Published var quickSeconds: Int = {
        let saved = UserDefaults.standard.integer(forKey: "quickSaveSeconds")
        return saved > 0 ? min(3600, saved) : 120
    }() {
        didSet {
            let bounded = max(1, min(3600, quickSeconds))
            if quickSeconds != bounded { quickSeconds = bounded; return }
            UserDefaults.standard.set(quickSeconds, forKey: "quickSaveSeconds")
        }
    }
    @Published var clipMinutes: Int = {
        let saved = UserDefaults.standard.integer(forKey: "historyMinutes")
        return saved == 0 ? 15 : min(15, max(1, saved))
    }()
    @Published var launchAtLogin = false
    @Published var minutes: Int = {
        let saved = UserDefaults.standard.integer(forKey: "historyMinutes")
        return saved == 0 ? 15 : min(60, max(1, saved))
    }() {
        didSet {
            let bounded = min(60, max(1, minutes))
            if minutes != bounded { minutes = bounded; return }
            UserDefaults.standard.set(minutes, forKey: "historyMinutes")
            clipMinutes = min(clipMinutes, minutes)
            capture?.setRetention(minutes: minutes)
            screenReplay?.setRetention(minutes: minutes)
        }
    }
    let clipsDirectory: URL = {
        #if TIMEFOLD_TESTING
        if let path = ProcessInfo.processInfo.environment["TIMEFOLD_TEST_CLIPS_DIRECTORY"] { return URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/Timefold Clips", isDirectory: true)
    }()
    private let controlQueue = DispatchQueue(label: "Timefold.control", qos: .userInitiated)
    private var generation: UInt64 = 0
    private var startCancellation: StartCancellation?
    private var capture: CaptureEngine?
    private var screenReplay: ScreenReplay?
    private var screenGeneration: UInt64 = 0
    private var screenStorageReady = true
    private var screenFailureMessage: String?
    private var observer: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var resumeAfterSleep = false
    private var watchdog: Timer?
    private var recoveryAttempts = 0

    func prepare() {
        ClipLibrary.shared.resumeAutomaticTranscriptions()
        do { try ScreenReplay.clearAbandoned() } catch { screenStorageReady = false; self.error = "Could not clear old screen history: \(error.localizedDescription)"; screenStatus = "Screen replay unavailable; restart Timefold to retry." }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isRunning || self.isStarting else { return }
            self.resumeAfterSleep = true
            self.stop(message: "Paused for sleep")
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.resumeAfterSleep else { return }
            self.resumeAfterSleep = false
            self.start()
        }
        // Only legacy releases wrote a rolling buffer to disk.
        do { try SegmentStore.clearAbandoned() } catch { self.error = "Could not clear old buffer: \(error.localizedDescription)"; return }
        if UserDefaults.standard.bool(forKey: "startedBefore") { start() }
        #if TIMEFOLD_TESTING
        if let path = ProcessInfo.processInfo.environment["TIMEFOLD_TEST_CLIP"] {
            var attempts = 0
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                attempts += 1
                guard let engine = self.capture, engine.availableSeconds > 0 else {
                    if attempts >= 60 {
                        timer.invalidate()
                        let message = "no capture: \(self.status): \(self.error ?? "none")"
                        try? message.write(to: URL(fileURLWithPath: path).appendingPathExtension("status"), atomically: true, encoding: .utf8)
                    }
                    return
                }
                timer.invalidate()
                let mode = ProcessInfo.processInfo.environment["TIMEFOLD_TEST_FAILURE"]
                let listeners = engine.deviceListenerCountTest
                let injected = mode == "device" ? engine.injectDeviceChangeTest() : true
                if mode == "1" { engine.injectFailureTest() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                    guard let self else { return }
                    let url = URL(fileURLWithPath: path)
                    guard let current = self.capture else {
                        try? "no capture: \(self.status): \(self.error ?? "none")".write(to: url.appendingPathExtension("status"), atomically: true, encoding: .utf8)
                        return
                    }
                    let recovered = self.interruptionNotice != nil
                    let synchronized = current.usesSynchronizedInput
                    current.saveLast(minutes: 1, to: url) { result in
                        let status: String
                        switch result {
                        case .success: status = "saved; recovered=\(recovered); synchronized=\(synchronized); listeners=\(listeners); injected=\(injected)"
                        case .failure(let error): status = "error: \(error.localizedDescription)"
                        }
                        try? status.write(to: url.appendingPathExtension("status"), atomically: true, encoding: .utf8)
                    }
                }
            }
        }
        #endif
    }

    func toggle() {
        if isRunning || isStarting { resumeAfterSleep = false; stop(message: "Paused") } else { start() }
    }

    func start() {
        guard !isRunning, !isStarting, !isFreezing else { return }
        if hasFrozenHistory, let previous = capture {
            capture = nil; hasFrozenHistory = false
            controlQueue.async { _ = previous.stop() }
        }
        generation &+= 1
        let token = generation
        isStarting = true; error = nil
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            beginCapture(token: token)
        case .notDetermined:
            status = "Waiting for microphone permission"
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.isStarting else { return }
                    if ok { self.beginCapture(token: token) }
                    else { self.isStarting = false; self.status = "Paused"; self.error = "Microphone access was denied. Enable it in Privacy & Security." }
                }
            }
        default:
            isStarting = false; status = "Paused"
            error = "Microphone access is unavailable. Enable it in Privacy & Security."
        }
    }

    private func beginCapture(token: UInt64, resuming previous: CaptureEngine? = nil) {
        status = previous == nil ? "Starting…" : "Reconnecting; keeping history…"
        let requestedMinutes = minutes
        let requestedMode = bufferMode
        let cancellation = StartCancellation()
        startCancellation = cancellation
        controlQueue.async { [weak self] in
            guard let self else { return }
            var retained = previous?.detachResumeState()
            var newEngine: CaptureEngine?
            do {
                if previous != nil && retained == nil { throw ReplayError.message("Could not retain the previous buffer") }
                weak var callbackEngine: CaptureEngine?
                let engine = try CaptureEngine(minutes: requestedMinutes, mode: requestedMode) { [weak self] message in
                    DispatchQueue.main.async {
                        guard let self, self.generation == token, let callbackEngine, self.capture === callbackEngine else { return }
                        self.freezeAfterFailure(message)
                    }
                }
                callbackEngine = engine
                newEngine = engine
                try engine.start(resuming: retained, cancelled: { cancellation.cancelled.load(ordering: .acquiring) })
                let accepted = DispatchQueue.main.sync { () -> Bool in
                    guard self.generation == token, self.isStarting, !engine.hasFailure else { return false }
                    engine.setRetention(minutes: self.minutes)
                    self.capture = engine
                    self.compatibilityTiming = !engine.usesSynchronizedInput
                    self.isStarting = false; self.isRunning = true; self.isFreezing = false; self.hasFrozenHistory = false
                    if self.screenEnabled { self.startScreenReplay() }
                    if previous != nil {
                        self.error = nil
                        self.interruptionNotice = "Audio was interrupted. The missing interval is silent in saved clips."
                    }
                    self.availableSeconds = previous == nil ? 0 : self.availableSeconds
                    self.status = "Waiting for audio…"
                    if !UserDefaults.standard.bool(forKey: "startedBefore") {
                        UserDefaults.standard.set(true, forKey: "startedBefore")
                        self.setLogin(true)
                    }
                    let startedAt = DispatchTime.now().uptimeNanoseconds
                    self.watchdog = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                        guard let self, let capture = self.capture else { return }
                        let available = capture.availableSeconds
                        if self.availableSeconds != available { self.availableSeconds = available }
                        if available > 0 && self.status != "Recording" { self.status = "Recording" }
                        if available > 0 && DispatchTime.now().uptimeNanoseconds - startedAt > 30_000_000_000 { self.recoveryAttempts = 0 }
                        if let issue = capture.healthIssue() { self.freezeAfterFailure(issue) }
                    }
                    return true
                }
                if !accepted {
                    _ = engine.stop(preserveBuffer: previous != nil)
                    if let state = engine.detachResumeState(), let previous { previous.restoreResumeState(state) }
                    DispatchQueue.main.async {
                        guard self.generation == token else { return }
                        self.isStarting = false; self.isFreezing = false
                        self.hasFrozenHistory = previous != nil
                        self.status = previous == nil ? "Capture stopped" : "Stopped; history available to save"
                        self.error = "Capture could not start reliably."
                    }
                }
            } catch {
                if let state = newEngine?.detachResumeState() { retained = state }
                if let retained, let previous { previous.restoreResumeState(retained) }
                DispatchQueue.main.async {
                    guard self.generation == token else { return }
                    self.isStarting = false; self.isFreezing = false
                    self.hasFrozenHistory = previous != nil
                    self.status = previous == nil ? "Paused" : "Stopped; history available to save"
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func freezeAfterFailure(_ message: String) {
        stopScreenReplay()
        guard let oldCapture = capture else {
            stop(message: "Capture stopped"); error = message; return
        }
        generation &+= 1
        let token = generation
        recoveryAttempts += 1
        watchdog?.invalidate(); watchdog = nil
        isRunning = false; isStarting = false; isFreezing = true
        status = "Capture stopped; preserving history"
        error = message
        controlQueue.async { [weak self] in
            _ = oldCapture.stop(preserveBuffer: true)
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.isFreezing = false; self.hasFrozenHistory = true
                self.status = "Stopped; history available to save"
                guard self.recoveryAttempts <= 3 else {
                    self.error = "Repeated interruptions. Save the preserved history before restarting."
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak oldCapture] in
                    guard let self, let oldCapture, self.generation == token, self.hasFrozenHistory, self.capture === oldCapture else { return }
                    self.generation &+= 1
                    self.isStarting = true; self.isFreezing = true
                    self.beginCapture(token: self.generation, resuming: oldCapture)
                }
            }
        }
    }

    func stop(message: String) {
        stopScreenReplay()
        generation &+= 1
        let token = generation
        startCancellation?.cancelled.store(true, ordering: .releasing)
        startCancellation = nil
        watchdog?.invalidate(); watchdog = nil
        let oldCapture = capture; capture = nil
        isRunning = false; isStarting = false; isFreezing = false; hasFrozenHistory = false; availableSeconds = 0; interruptionNotice = nil; compatibilityTiming = false; recoveryAttempts = 0; status = message
        if let oldCapture {
            controlQueue.async { [weak self] in
                let cleanupError = oldCapture.stop()
                if let cleanupError {
                    DispatchQueue.main.async { if let self, self.generation == token { self.error = cleanupError } }
                }
            }
        }
    }

    func setScreenEnabled(_ enabled: Bool) {
        screenEnabled = enabled; UserDefaults.standard.set(enabled, forKey: "screenReplayEnabled")
        if !enabled, error == screenFailureMessage { error = nil; screenFailureMessage = nil }
        if enabled { if isRunning { startScreenReplay() } else { screenStatus = "Screen replay will start with recording." } }
        else { stopScreenReplay() }
    }
    private func stopScreenReplay() {
        screenGeneration &+= 1; screenStarting = false; screenStatus = nil
        let previous = screenReplay; screenReplay = nil; previous?.stop()
    }
    private func startScreenReplay() {
        guard screenEnabled, isRunning, screenReplay == nil, !screenStarting else { return }
        guard screenStorageReady else { screenStatus = "Screen replay unavailable; restart Timefold to retry."; return }
        screenGeneration &+= 1; let token = screenGeneration; screenStarting = true; screenStatus = "Starting screen replay…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            var recorder: ScreenReplay?
            do {
                let next = try ScreenReplay(minutes: self.minutes, format: self.screenFormat) { [weak self] message in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.screenGeneration == token else { return }
                        self.screenCaptureFailed(message)
                    }
                }
                recorder = next
                self.screenReplay = next
                try await next.start()
                guard self.screenGeneration == token, self.screenEnabled, self.isRunning else { next.stop(); return }
                self.screenReplay = next; self.screenStarting = false; self.screenStatus = "Screen replay on"
                if self.error == self.screenFailureMessage { self.error = nil; self.screenFailureMessage = nil }
            } catch {
                recorder?.stop()
                guard self.screenGeneration == token else { return }
                self.screenCaptureFailed("Could not start screen replay: \(error.localizedDescription)")
            }
        }
    }

    private func screenCaptureFailed(_ message: String) {
        screenGeneration &+= 1; screenReplay = nil; screenStarting = false
        screenStatus = "Screen replay unavailable. Turn it off and on to retry."
        screenFailureMessage = message; error = message
    }

    func setBufferMode(_ mode: BufferMode) {
        guard mode != bufferMode, !isChangingMode, !isStarting else { return }
        guard let engine = capture else {
            bufferMode = mode; UserDefaults.standard.set(mode.rawValue, forKey: "bufferMode"); return
        }
        isChangingMode = true
        engine.setMode(mode) { [weak self, weak engine] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isChangingMode = false
                guard self.capture === engine else { return }
                switch result {
                case .success: self.bufferMode = mode; UserDefaults.standard.set(mode.rawValue, forKey: "bufferMode")
                case .failure(let error): self.error = "Could not change buffer mode: \(error.localizedDescription)"
                }
            }
        }
    }

    func save() { save(seconds: min(clipMinutes, minutes) * 60) }

    func save(seconds: Int) {
        guard let capture, !isSaving else { return }
        isSaving = true; error = nil
        do { try FileManager.default.createDirectory(at: clipsDirectory, withIntermediateDirectories: true) }
        catch { isSaving = false; self.error = error.localizedDescription; return }
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let output = clipsDirectory.appendingPathComponent("Timefold \(formatter.string(from: Date()))-\(UUID().uuidString.prefix(6)).m4a")
        let screen = screenStarting ? nil : screenReplay
        let expectedScreen = screenEnabled
        let videoGroup = DispatchGroup(); let snapshotBox = ScreenSnapshotBox()
        if screen != nil { ClipLibrary.shared.screenExports.insert(output) }
        capture.saveLast(seconds: min(max(1, seconds), minutes * 60), to: output, snapshotReady: { host, duration in
            guard let screen else { return }
            guard let host else { snapshotBox.set(.failure(ReplayError.message("Audio timing was unavailable."))); return }
            videoGroup.enter()
            screen.snapshot(audioEnd: Double(host) / 1_000_000_000, duration: duration) { result in snapshotBox.set(result); videoGroup.leave() }
        }) { [weak self] result in
            DispatchQueue.main.async {
                self?.isSaving = false
                switch result {
                case .success:
                    self?.lastSaved = output; self?.justSaved = true; ClipLibrary.shared.refresh()
                    if expectedScreen && screen == nil { self?.error = "Audio saved, but screen replay was not ready." }
                    if self?.automaticallyTranscribe == true { ClipLibrary.shared.enqueueAutomaticTranscription(output) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in if self?.lastSaved == output { self?.justSaved = false } }
                case .failure(let error): self?.error = "Could not save clip: \(error.localizedDescription)"
                }
            }
            guard screen != nil else { return }
            videoGroup.notify(queue: .global(qos: .utility)) {
                guard case .success = result else {
                    if case .success(let snapshot) = snapshotBox.get() { try? FileManager.default.removeItem(at: snapshot.directory) }
                    DispatchQueue.main.async { ClipLibrary.shared.screenExports.remove(output) }
                    return
                }
                guard let snapshotResult = snapshotBox.get() else {
                    DispatchQueue.main.async { ClipLibrary.shared.screenExports.remove(output); self?.error = "Audio saved, but screen history was unavailable." }
                    return
                }
                switch snapshotResult {
                case .failure(let error): DispatchQueue.main.async { ClipLibrary.shared.screenExports.remove(output); self?.error = "Audio saved, but screen replay failed: \(error.localizedDescription)" }
                case .success(let snapshot):
                    Task { @MainActor [weak self] in
                        do {
                            try await ScreenReplay.export(snapshot, audio: output, destination: output.appendingPathExtension("mov"))
                            do {
                                try CaptionFiles.writeTiming(ScreenCaptionTiming(version: 1, audioOffset: snapshot.captionOffset, duration: snapshot.captionDuration), for: output)
                                try CaptionFiles.synchronize(for: output)
                            } catch { self?.error = "Screen clip saved, but captions could not be prepared: \(error.localizedDescription)" }
                            ClipLibrary.shared.screenExports.remove(output); ClipLibrary.shared.refresh()
                            if self?.screenEnabled == true { self?.screenStatus = snapshot.isShorterThanAudio ? "Screen clip saved with shorter history" : "Screen replay on" }
                        }
                        catch { ClipLibrary.shared.screenExports.remove(output); self?.error = "Audio saved, but screen replay failed: \(error.localizedDescription)" }
                    }
                }
            }
        }
    }

    #if TIMEFOLD_TESTING
    func configureScreenSaveTest(capture: CaptureEngine, screen: ScreenReplay) { self.capture = capture; self.screenReplay = screen; self.isRunning = true }
    func failScreenReplayTest() { screenCaptureFailed("Test screen failure") }
    #endif

    func setLogin(_ enabled: Bool) {
        do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; launchAtLogin = SMAppService.mainApp.status == .enabled }
        catch { self.error = "Could not change login setting: \(error.localizedDescription)"; launchAtLogin = SMAppService.mainApp.status == .enabled }
    }
    func shutdown() {
        let screen = screenReplay; screenReplay = nil; screenGeneration &+= 1
        screen?.stopAndWait()
        do { try ScreenReplay.clearAbandoned() } catch { self.error = "Could not clear temporary screen history: \(error.localizedDescription)" }
        stop(message: "Paused"); if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }; if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) } }
}
