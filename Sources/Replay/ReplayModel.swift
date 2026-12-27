import Foundation
import AVFoundation
import AppKit
import ScreenCaptureKit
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
    enum CaptureStatus: String {
        case paused = "Paused"
        case pausing = "Pausing…"
        case reconnecting = "Reconnecting…"
        case permissionNeeded = "Microphone access needed"
        case ready = "Ready to start"
        case requesting = "Waiting for microphone permission"
        case starting = "Starting…"
        case waiting = "Waiting for audio…"
        case recording = "Recording"
        case stopped = "Recording stopped"
    }
    static let shared = ReplayModel()
    @Published var isRunning = false
    @Published var isStarting = false
    @Published var isSaving = false
    @Published private(set) var audioEnabled = !UserDefaults.standard.bool(forKey: "audioCaptureDisabled")
    @Published private(set) var screenEnabled = UserDefaults.standard.bool(forKey: "screenReplayEnabled")
    enum ScreenState: Equatable {
        case off, starting, recording, needsAccess, paused(String), unavailable(String)
    }
    @Published private(set) var screenState: ScreenState = .off
    var screenIsRecording: Bool { screenState == .recording && isRunning }
    var screenUnavailable: Bool {
        switch screenState {
        case .needsAccess, .paused, .unavailable: return true
        default: return false
        }
    }
    @Published private(set) var excludedApps: [ExcludedApp] = ScreenExclusions.load()
    @Published private(set) var storageUsage: StorageUsage?
    @Published private(set) var isMeasuringStorage = false
    @Published private(set) var isClearingCache = false
    @Published var automaticallyTranscribe = UserDefaults.standard.object(forKey: "automaticallyTranscribe") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(automaticallyTranscribe, forKey: "automaticallyTranscribe")
            ClipLibrary.shared.setAutomaticTranscription(automaticallyTranscribe)
        }
    }
    @Published private(set) var isChangingMode = false
    @Published private(set) var bufferMode: BufferMode = BufferMode(rawValue: UserDefaults.standard.string(forKey: "bufferMode") ?? "") ?? .defaultMode
    @Published var availableSeconds = 0
    @Published var hasFrozenHistory = false
    @Published var isFreezing = false
    private struct History {
        let engine: CaptureEngine?
        let end: Double?
        let screen: ScreenReplay?
        let seconds: Int
    }
    @Published private var previous: History?
    private var frozenScreen: ScreenReplay?
    var previousSeconds: Int { previous?.seconds ?? 0 }
    @Published private(set) var permissionNeeded = false
    @Published private(set) var saveProgress = 0.0
    @Published private(set) var saveStarted = Date()
    @Published private(set) var saveNotice: String?
    @Published private(set) var settingsNotice: String?
    private var currentSave: URL?
    private var permissionTimer: Timer?
    private var sleeping = false
    var canSave: Bool { (isRunning || hasFrozenHistory) && !isSaving && !isFreezing && !isClearingCache && availableSeconds > 0 }
    var selectedDuration: Int { min(quickSeconds, minutes * 60, availableSeconds) }
    @Published private var history: CaptureEngine.History?
    @Published private var coverage: [Range<Double>]?
    @Published private(set) var latestSummary = ""
    @Published private(set) var saveFailed = false
    private var saveDuration = 0.0
    var remainingSpace: (URL) -> Int64? = {
        try? $0.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }

    var timeline: ReplayTimeline? {
        guard let history, availableSeconds > 0 else { return nil }
        return ReplayTimeline(session: history.session, end: history.end,
                              available: history.available, requested: min(quickSeconds, minutes * 60),
                              paused: hasFrozenHistory, gaps: history.gaps, video: coverage)
    }
    var screenOnly: Bool { capture == nil && ((!audioEnabled && isRunning) || hasFrozenHistory) }
    var gapInSelection: Bool { timeline?.gaps.isEmpty == false }
    private var selectedScreen: ScreenReplay? { hasFrozenHistory ? frozenScreen : (screenIsRecording ? screenReplay : nil) }

    func refreshTimeline() {
        let screen = selectedScreen
        let token = generation
        guard let engine = capture else {
            guard let screen else { return }
            screen.readCoverage { [weak self] intervals in
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.selectedScreen === screen,
                          self.capture == nil, let first = intervals.first, let last = intervals.last else { return }
                    let duration = min(Double(self.minutes * 60), last.upperBound - first.lowerBound)
                    self.history = CaptureEngine.History(session: screen.sessionID, end: last.upperBound, available: duration, gaps: [])
                    self.coverage = intervals
                    self.availableSeconds = Int(duration)
                    if self.isRunning { self.status = .recording }
                }
            }
            return
        }
        engine.readHistory { [weak self] audio in
            let publish: ([Range<Double>]) -> Void = { intervals in
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.capture === engine,
                          self.selectedScreen === screen else { return }
                    self.history = audio
                    self.coverage = intervals
                }
            }
            if let screen { screen.readCoverage(publish) } else { publish([]) }
        }
    }

    func openLatest() {
        guard let url = lastSaved else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            lastSaved = nil
            showNotice("The latest clip was moved or deleted.")
            return
        }
        ClipLibrary.shared.open(selecting: url)
    }

    @Published var compatibilityTiming = false
    @Published private(set) var status: CaptureStatus = .paused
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
            if isRunning { capture?.setRetention(minutes: minutes) }
            screenReplay?.setRetention(minutes: minutes)
        }
    }
    let clipsDirectory: URL = {
        #if REPLAY_TESTING
        if let path = ProcessInfo.processInfo.environment["REPLAY_TEST_CLIPS_DIRECTORY"] { return URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/Replay Clips", isDirectory: true)
    }()
    private let controlQueue = DispatchQueue(label: "Replay.control", qos: .userInitiated)
    private var generation: UInt64 = 0
    private var startCancellation: StartCancellation?
    private var capture: CaptureEngine?
    private var screenReplay: ScreenReplay?
    private var screenGeneration: UInt64 = 0
    private var screenStorageReady = true
    private var nextScreenCheck: TimeInterval = 0
    private var screenRetryDelay: TimeInterval = 2
    private var screenStartTime: TimeInterval = 0
    private var canPromptForScreen = false
    var hasScreenAccess: () -> Bool = CGPreflightScreenCaptureAccess
    var beginScreenStream: @MainActor (ScreenReplay) async throws -> Void = { try await $0.start() }
    var updateScreenExclusions: @MainActor (ScreenReplay, Set<String>) async throws -> Void = { try await $0.updateExcludedApps($1) }
    private var observer: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var resumeAfterSleep = false
    private var watchdog: Timer?
    private var recoveryAttempts = 0

    func prepare() {
        if automaticallyTranscribe { ClipLibrary.shared.resumeAutomaticTranscriptions() }
        do { try ScreenReplay.clearAbandoned() } catch { screenStorageReady = false }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.sleeping = true
            self.resumeAfterSleep = self.isRunning || self.isStarting || self.status == .reconnecting
            if self.isRunning || self.isStarting { self.pause() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sleeping = false
            self?.resumeIfAwake()
        }
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            self?.handleApplicationLifecycle(note)
        }
        terminateObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            self?.handleApplicationLifecycle(note)
        }
        // Only legacy releases wrote a rolling buffer to disk.
        do { try SegmentStore.clearAbandoned() } catch { self.error = "Could not clear old buffer: \(error.localizedDescription)"; return }
        if UserDefaults.standard.bool(forKey: "startedBefore") { start() }
        #if REPLAY_TESTING
        if let path = ProcessInfo.processInfo.environment["REPLAY_TEST_CLIP"] {
            var attempts = 0
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                attempts += 1
                guard let engine = self.capture, engine.availableSeconds > 0 else {
                    if attempts >= 60 {
                        timer.invalidate()
                        let message = "no capture: \(self.status.rawValue): \(self.error ?? "none")"
                        try? message.write(to: URL(fileURLWithPath: path).appendingPathExtension("status"), atomically: true, encoding: .utf8)
                    }
                    return
                }
                timer.invalidate()
                let mode = ProcessInfo.processInfo.environment["REPLAY_TEST_FAILURE"]
                let listeners = engine.deviceListenerCountTest
                let injected = mode == "device" ? engine.injectDeviceChangeTest() : true
                if mode == "1" { engine.injectFailureTest() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                    guard let self else { return }
                    let url = URL(fileURLWithPath: path)
                    guard let current = self.capture else {
                        try? "no capture: \(self.status.rawValue): \(self.error ?? "none")".write(to: url.appendingPathExtension("status"), atomically: true, encoding: .utf8)
                        return
                    }
                    let recovered = self.history?.gaps.isEmpty == false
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

    private func resumeIfAwake() {
        guard resumeAfterSleep, !sleeping, !isFreezing else { return }
        resumeAfterSleep = false
        start()
    }

    func toggle() {
        resumeAfterSleep = false
        if permissionNeeded {
            permissionTimer?.invalidate()
            permissionNeeded = false
            status = .paused
        } else if isRunning || isStarting { pause() } else { start() }
    }

    private func pause() {
        guard !isFreezing else { return }
        if screenOnly && isRunning {
            generation &+= 1
            watchdog?.invalidate()
            isRunning = false
            status = .paused
            hasFrozenHistory = availableSeconds > 0
            if hasFrozenHistory {
                frozenScreen = screenReplay
                screenReplay = nil
                frozenScreen?.freeze()
            }
            stopScreenReplay()
            refreshTimeline()
            return
        }
        guard isRunning, let engine = capture else {
            if hasFrozenHistory {
                generation &+= 1
                isStarting = false
                status = .paused
            } else { stop() }
            return
        }
        generation &+= 1
        let token = generation
        watchdog?.invalidate(); watchdog = nil
        isRunning = false; isFreezing = true; status = .pausing
        if screenState == .recording {
            frozenScreen = screenReplay
            screenReplay = nil
            frozenScreen?.freeze()
        }
        stopScreenReplay()
        controlQueue.async { [weak self] in
            _ = engine.stop(preserveBuffer: true)
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.isFreezing = false
                self.availableSeconds = engine.hasFreshAudio ? engine.availableSeconds : max(self.availableSeconds, engine.availableSeconds)
                self.hasFrozenHistory = self.availableSeconds > 0
                self.refreshTimeline()
                self.status = .paused
                self.recoveryAttempts = 0
                if !self.hasFrozenHistory { self.discardFrozen() }
                self.resumeIfAwake()
            }
        }
    }

    func discardPrevious() {
        guard let history = previous else { return }
        previous = nil
        if hasFrozenHistory { error = nil }
        history.screen?.stop()
        controlQueue.async { _ = history.engine?.stop() }
    }

    func discardFrozen() {
        guard !isRunning, !isStarting, !isFreezing else { return }
        frozenScreen?.stop(); frozenScreen = nil
        stop()
        error = nil
    }

    private func archiveHistory() -> Bool {
        guard hasFrozenHistory else { return true }
        guard previous == nil else {
            error = "Save or discard the previous session before resuming."
            return false
        }
        previous = History(engine: capture, end: history?.end, screen: frozenScreen, seconds: availableSeconds)
        capture = nil; frozenScreen = nil; hasFrozenHistory = false
        availableSeconds = 0; history = nil
        return true
    }

    private func waitForPermission() {
        if screenReplay != nil {
            resumeSilentScreen("Microphone access is required for audio. Screen recording continues.")
            return
        }
        isStarting = false; status = .permissionNeeded
        permissionNeeded = true
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self, self.permissionNeeded else { timer.invalidate(); return }
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                timer.invalidate()
                self.permissionNeeded = false
                self.status = .ready
                if !self.sleeping { self.start() }
            }
        }
    }

    func start() {
        guard !sleeping, !isRunning, !isStarting, !isFreezing else { return }
        permissionTimer?.invalidate(); permissionNeeded = false
        recoveryAttempts = 0
        generation &+= 1
        let token = generation
        isStarting = true; error = nil
        if !audioEnabled {
            isStarting = false
            guard screenEnabled else { status = .paused; return }
            guard archiveHistory() else { status = .paused; return }
            startScreenOnly()
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            beginCapture(token: token)
        case .notDetermined:
            status = .requesting
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.isStarting else { return }
                    if ok { self.beginCapture(token: token) }
                    else { self.waitForPermission() }
                }
            }
        default:
            waitForPermission()
        }
    }

    private func beginCapture(token: UInt64, resuming previous: CaptureEngine? = nil) {
        guard audioEnabled else { isStarting = false; return }
        if previous == nil && !archiveHistory() { isStarting = false; status = .paused; return }
        status = previous == nil ? .starting : .reconnecting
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
                let engine = try CaptureEngine(minutes: requestedMinutes, mode: requestedMode) { [weak self] _ in
                    DispatchQueue.main.async {
                        guard let self, self.generation == token, let callbackEngine, self.capture === callbackEngine else { return }
                        self.freezeAfterFailure()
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
                    if self.sleeping {
                        self.pause()
                        return true
                    }
                    self.checkScreenReplay()
                    self.error = nil
                    self.availableSeconds = previous == nil ? 0 : self.availableSeconds
                    self.status = previous == nil ? .waiting : .reconnecting
                    UserDefaults.standard.set(true, forKey: "startedBefore")
                    self.history = nil
                    self.watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
                        guard let self, self.generation == token, let capture = self.capture else { timer.invalidate(); return }
                        if capture.healthIssue() != nil { self.freezeAfterFailure(); return }
                        self.checkScreenReplay()
                        guard capture.hasFreshAudio else { return }
                        if self.status != .recording {
                            self.status = .recording
                        }
                        if self.availableSeconds != capture.availableSeconds { self.availableSeconds = capture.availableSeconds }
                        self.refreshTimeline()
                    }
                    return true
                }
                if !accepted {
                    _ = engine.stop(preserveBuffer: previous != nil)
                    if let state = engine.detachResumeState(), let previous { previous.restoreResumeState(state) }
                    DispatchQueue.main.async {
                        guard self.generation == token else { return }
                        self.startFailed("Capture could not start reliably.", restoring: previous)
                    }
                }
            } catch {
                if let state = newEngine?.detachResumeState() { retained = state }
                if let retained, let previous { previous.restoreResumeState(retained) }
                DispatchQueue.main.async {
                    guard self.generation == token else { return }
                    self.startFailed(error.localizedDescription, restoring: previous)
                }
            }
        }
    }

    private func startFailed(_ reason: String, restoring old: CaptureEngine?) {
        if screenReplay != nil && capture == nil && !sleeping {
            resumeSilentScreen("Audio unavailable. Screen recording continues. " + reason)
            return
        }
        isStarting = false; isFreezing = false
        hasFrozenHistory = old != nil
        status = .stopped
        if sleeping || resumeAfterSleep { resumeIfAwake(); return }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
            waitForPermission()
            return
        }
        guard recoveryAttempts > 0, recoveryAttempts < 3 else {
            error = reason
            return
        }
        recoveryAttempts += 1
        status = .reconnecting
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == token, !self.sleeping else { return }
            self.isStarting = true
            self.isFreezing = old != nil
            self.beginCapture(token: token, resuming: old)
        }
    }

    private func freezeAfterFailure() {
        guard let engine = capture, isRunning else { return }
        stopScreenReplay()
        generation &+= 1
        let token = generation
        // Fresh frames prove the previous restart worked, even between watchdog ticks.
        recoveryAttempts = engine.hasFreshAudio ? 1 : recoveryAttempts + 1
        watchdog?.invalidate(); watchdog = nil
        isRunning = false; isFreezing = true
        status = .reconnecting
        controlQueue.async { [weak self] in
            _ = engine.stop(preserveBuffer: true)
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.isFreezing = false
                self.availableSeconds = max(self.availableSeconds, engine.availableSeconds)
                self.hasFrozenHistory = self.availableSeconds > 0
                self.refreshTimeline()
                if self.sleeping || self.resumeAfterSleep {
                    self.status = .paused
                    self.resumeIfAwake()
                    return
                }
                guard self.recoveryAttempts <= 3 else {
                    self.status = .stopped
                    self.error = "Recording stopped after repeated interruptions. Check your audio devices and retry."
                    return
                }
                self.isStarting = true
                let canReconnect = self.hasFrozenHistory
                self.isFreezing = canReconnect
                self.beginCapture(token: token, resuming: canReconnect ? engine : nil)
            }
        }
    }

    private func stop() {
        stopScreenReplay()
        generation &+= 1
        let token = generation
        startCancellation?.cancelled.store(true, ordering: .releasing)
        startCancellation = nil
        watchdog?.invalidate(); watchdog = nil
        let oldCapture = capture; capture = nil
        isRunning = false; isStarting = false; isFreezing = false; hasFrozenHistory = false; availableSeconds = 0; history = nil; compatibilityTiming = false; recoveryAttempts = 0; status = .paused
        if let oldCapture {
            controlQueue.async { [weak self] in
                let cleanupError = oldCapture.stop()
                if let cleanupError {
                    DispatchQueue.main.async { if let self, self.generation == token { self.error = cleanupError } }
                }
            }
        }
    }

    private func resumeSilentScreen(_ message: String) {
        isStarting = false
        audioEnabled = false
        UserDefaults.standard.set(true, forKey: "audioCaptureDisabled")
        startScreenOnly()
        showNotice(message)
    }

    private func startScreenOnly() {
        isRunning = true
        status = .starting
        compatibilityTiming = false
        UserDefaults.standard.set(true, forKey: "startedBefore")
        checkScreenReplay()
        refreshTimeline()
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, self.screenOnly, self.isRunning else { timer.invalidate(); return }
            self.checkScreenReplay()
            self.refreshTimeline()
        }
    }

    func setAudioEnabled(_ enabled: Bool) {
        guard enabled != audioEnabled, !isFreezing else { return }
        audioEnabled = enabled
        UserDefaults.standard.set(!enabled, forKey: "audioCaptureDisabled")
        if enabled {
            if isRunning && capture == nil {
                watchdog?.invalidate()
                isRunning = false
                availableSeconds = 0
                history = nil
                start()
            }
            return
        }
        permissionTimer?.invalidate()
        let waiting = permissionNeeded
        permissionNeeded = false
        if isStarting || waiting {
            pause()
            if screenEnabled && !sleeping { start() }
            return
        }
        guard isRunning, let engine = capture else {
            generation &+= 1
            status = .paused
            return
        }
        guard screenEnabled, previous == nil || availableSeconds == 0 else {
            pause()
            if screenEnabled { showNotice("Save or discard the previous session to resume screen capture.") }
            return
        }
        generation &+= 1
        watchdog?.invalidate()
        capture = nil
        if availableSeconds > 0 {
            previous = History(engine: engine, end: nil, screen: nil, seconds: availableSeconds)
        }
        let preserve = previous?.engine === engine
        controlQueue.async { _ = engine.stop(preserveBuffer: preserve) }
        availableSeconds = 0
        history = nil
        startScreenOnly()
    }

    func setScreenEnabled(_ enabled: Bool) {
        screenEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "screenReplayEnabled")
        canPromptForScreen = enabled
        if enabled { checkScreenReplay() }
        else if screenOnly && isRunning { pause() }
        else { stopScreenReplay() }
    }

    private func stopScreenReplay() {
        screenGeneration &+= 1
        screenState = .off
        nextScreenCheck = 0
        screenRetryDelay = 2
        let previous = screenReplay
        screenReplay = nil
        coverage = []
        previous?.stop()
    }

    // Called by the audio watchdog. Only an explicit enable may trigger a permission prompt.
    func checkScreenReplay(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard screenEnabled, isRunning, !sleeping, !isClearingCache, screenReplay == nil,
              screenState != .starting, now >= nextScreenCheck else { return }
        if !canPromptForScreen && !hasScreenAccess() {
            if screenState != .needsAccess { screenState = .needsAccess }
            nextScreenCheck = now + 2
            return
        }
        if !screenStorageReady {
            do {
                try ScreenReplay.clearAbandoned()
                screenStorageReady = true
            } catch {
                screenCaptureFailed(error)
                return
            }
        }
        canPromptForScreen = false
        nextScreenCheck = .infinity
        screenGeneration &+= 1
        let token = screenGeneration
        if screenState == .off || screenState == .needsAccess { screenState = .starting }
        Task { @MainActor [weak self] in
            guard let self, self.screenGeneration == token else { return }
            do {
                let excluded = ScreenExclusions.normalizedBundleIDs(self.excludedApps)
                let next = try ScreenReplay(minutes: self.minutes, excludedBundleIDs: excluded) { [weak self] error in
                    DispatchQueue.main.async {
                        guard let self, self.screenGeneration == token else { return }
                        self.screenCaptureFailed(error)
                    }
                }
                self.coverage = nil
                self.screenReplay = next
                try await self.beginScreenStream(next)
                guard self.screenGeneration == token else { next.stop(); return }
                self.screenStartTime = ProcessInfo.processInfo.systemUptime
                self.screenState = .recording
                self.refreshTimeline()
            } catch {
                guard self.screenGeneration == token else { return }
                self.screenCaptureFailed(error)
            }
        }
    }

    private func handleApplicationLifecycle(_ notification: Notification) {
        guard screenReplay != nil, !excludedApps.isEmpty else { return }
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard let changedID = ScreenExclusions.normalized(app?.bundleIdentifier),
              ScreenExclusions.normalizedBundleIDs(excludedApps).contains(changedID) else { return }
        applyScreenExclusions()
    }

    func addExcludedApp(_ app: ExcludedApp) {
        guard ScreenExclusions.normalized(app.bundleIdentifier) != nil else { return }
        if !excludedApps.contains(where: { $0.id == app.id }) {
            excludedApps.append(app)
        }
        ScreenExclusions.save(excludedApps)
        excludedApps = ScreenExclusions.load()
        applyScreenExclusions()
    }

    func removeExcludedApp(_ app: ExcludedApp) {
        excludedApps.removeAll { $0.id == app.id }
        ScreenExclusions.save(excludedApps)
        applyScreenExclusions()
    }

    func applyScreenExclusions() {
        guard let active = screenReplay else { return }
        let token = screenGeneration
        let ids = ScreenExclusions.normalizedBundleIDs(excludedApps)
        Task { @MainActor [weak self] in
            guard let self, self.screenGeneration == token, self.screenReplay === active else { return }
            do {
                try await self.updateScreenExclusions(active, ids)
            } catch {
                guard self.screenGeneration == token, self.screenReplay === active else { return }
                let ns = error as NSError
                let finalError: Error
                if error is ScreenReplayError || (ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.Code.userDeclined.rawValue) {
                    finalError = error
                } else {
                    finalError = ScreenReplayError.exclusionUnavailable(error.localizedDescription)
                }
                self.screenCaptureFailed(finalError)
            }
        }
    }

    func retryScreenReplay() {
        guard screenEnabled else { return }
        screenRetryDelay = 2
        nextScreenCheck = 0
        if case .paused = screenState { screenState = .off }
        else if case .unavailable = screenState { screenState = .off }
        checkScreenReplay()
    }

    func refreshStorageUsage() {
        guard !isMeasuringStorage else { return }
        isMeasuringStorage = true
        let screenRoot = ScreenReplay.storageRoot
        let activeDir = screenReplay?.sessionDirectory
        let clipsDir = clipsDirectory
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let measured = StorageUsage.measure(screenRoot: screenRoot, activeScreenDirectory: activeDir, clipsDirectory: clipsDir)
            DispatchQueue.main.async {
                guard let self else { return }
                self.storageUsage = measured
                self.isMeasuringStorage = false
            }
        }
    }

    func clearScreenCache() {
        guard !isSaving, !isFreezing, !isClearingCache else { return }
        isClearingCache = true
        settingsNotice = nil
        nextScreenCheck = .infinity
        let restartScreen = isRunning && screenEnabled && screenReplay != nil
        var toStop: [ScreenReplay] = []
        if let active = screenReplay {
            screenGeneration &+= 1
            screenReplay = nil
            coverage = []
            screenState = .off
            toStop.append(active)
            if screenOnly {
                availableSeconds = 0
                history = nil
            }
        }
        if let frozen = frozenScreen {
            frozenScreen = nil
            toStop.append(frozen)
            if screenOnly {
                hasFrozenHistory = false
                availableSeconds = 0
                history = nil
            }
        }
        if let prev = previous, let prevScreen = prev.screen {
            toStop.append(prevScreen)
            if prev.engine != nil {
                previous = History(engine: prev.engine, end: prev.end, screen: nil, seconds: prev.seconds)
            } else {
                previous = nil
            }
        }
        refreshTimeline()
        let screenRoot = ScreenReplay.storageRoot
        DispatchQueue.global(qos: .utility).async { [weak self] in
            for session in toStop { session.stopAndWait() }
            var failure: String?
            do {
                _ = try StorageUsage.clearScreenCache(screenRoot: screenRoot)
            } catch {
                failure = "Could not clear screen cache: \(error.localizedDescription)"
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isClearingCache = false
                if let failure { self.settingsNotice = failure }
                if restartScreen, self.isRunning, self.screenEnabled, self.screenReplay == nil {
                    self.screenRetryDelay = 2
                    self.nextScreenCheck = 0
                    self.checkScreenReplay()
                }
                self.refreshStorageUsage()
            }
        }
    }

    private func screenCaptureFailed(_ error: Error) {
        let failure = error as NSError
        if failure.domain == SCStreamErrorDomain && failure.code == SCStreamError.Code.userStopped.rawValue {
            setScreenEnabled(false)
            return
        }
        screenGeneration &+= 1
        let previous = screenReplay
        screenReplay = nil
        coverage = []
        previous?.stop()
        if let screenError = error as? ScreenReplayError {
            if screenOnly && isRunning {
                status = .paused
                availableSeconds = 0
                history = nil
            }
            screenState = .paused(screenError.localizedDescription)
            nextScreenCheck = .infinity
            return
        }
        if screenOnly && isRunning {
            status = .reconnecting
            availableSeconds = 0
            history = nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        if screenState == .recording && now - screenStartTime > 30 { screenRetryDelay = 2 }
        if failure.domain == SCStreamErrorDomain && failure.code == SCStreamError.Code.userDeclined.rawValue {
            screenState = .needsAccess
        } else {
            screenState = .unavailable(error.localizedDescription)
        }
        nextScreenCheck = now + screenRetryDelay
        screenRetryDelay = min(30, screenRetryDelay * 2)
    }

    func setBufferMode(_ mode: BufferMode) {
        guard mode != bufferMode, !isChangingMode, !isStarting else { return }
        settingsNotice = nil
        guard isRunning, let engine = capture else {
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
                case .failure(let error): self.settingsNotice = "Could not change buffer mode: \(error.localizedDescription)"
                }
            }
        }
    }

    func save() { save(seconds: min(clipMinutes, minutes) * 60) }

    func save(seconds: Int) {
        guard !isSaving else { return }
        if screenOnly {
            guard canSave, let screen = selectedScreen, let history else {
                showNotice("Waiting for screen history…")
                return
            }
            let end = hasFrozenHistory ? history.end : max(history.end, CMClockGetTime(CMClockGetHostTimeClock()).seconds)
            saveScreen(screen, end: end, seconds: min(seconds, availableSeconds, minutes * 60), archived: false)
            return
        }
        guard canSave, let capture else {
            showNotice(isRunning ? "Waiting for audio…" : "Start recording to save audio.")
            return
        }
        let screen = selectedScreen
        export(capture, screen: screen, seconds: min(max(1, seconds), minutes * 60), archived: false)
    }

    func savePrevious() {
        guard let previous, !isSaving else { return }
        if let engine = previous.engine {
            export(engine, screen: previous.screen, seconds: 3600, archived: true)
        } else if let screen = previous.screen, let end = previous.end {
            saveScreen(screen, end: end, seconds: previous.seconds, archived: true)
        }
    }

    private var noticeID = UUID()
    func showNotice(_ message: String) {
        let id = UUID()
        noticeID = id
        justSaved = false
        saveNotice = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.noticeID == id else { return }
            self.saveNotice = nil
        }
    }

    private func saveFailure(_ message: String) {
        saveFailed = true
        showNotice(message + (isRunning ? " New recordings replace older history." : ""))
    }

    private func saveScreen(_ screen: ScreenReplay, end: Double, seconds: Int, archived: Bool) {
        do { try FileManager.default.createDirectory(at: clipsDirectory, withIntermediateDirectories: true) }
        catch { saveFailure(error.localizedDescription); return }
        if let free = remainingSpace(clipsDirectory), free < Int64(seconds * ScreenReplay.bitRate / 8) {
            saveFailure("Not enough disk space for video.")
            return
        }
        let output = clipURL(extension: "mov")
        saveNotice = nil
        isSaving = true
        saveFailed = false
        justSaved = false
        saveStarted = Date()
        saveProgress = 1
        screen.snapshot(audioEnd: end, duration: Double(seconds)) { result in
            Task { @MainActor in
                defer { self.isSaving = false }
                do {
                    let snapshot = try result.get()
                    try await ScreenReplay.export(snapshot, audio: nil, destination: output)
                    self.lastSaved = output
                    self.latestSummary = timeLabel(Int(snapshot.captionDuration.rounded())) + " screen only"
                    ClipLibrary.shared.refresh()
                    if archived && self.previous?.screen === screen { self.discardPrevious() }
                    self.showNotice("Saved " + self.latestSummary)
                    self.justSaved = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                        if self?.lastSaved == output { self?.justSaved = false }
                    }
                } catch { self.saveFailure("Could not save screen. " + error.localizedDescription) }
            }
        }
    }

    private func clipURL(extension suffix: String) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return clipsDirectory.appendingPathComponent("Replay \(formatter.string(from: Date()))-\(UUID().uuidString.prefix(6))." + suffix)
    }

    private func export(_ engine: CaptureEngine, screen: ScreenReplay?, seconds: Int, archived: Bool) {
        saveFailed = false
        do { try FileManager.default.createDirectory(at: clipsDirectory, withIntermediateDirectories: true) }
        catch { saveFailure("Could not save audio. " + error.localizedDescription); return }
        let duration = Int64(min(seconds, engine.availableSeconds))
        // AAC at 192 kbps plus container overhead. Check video separately so audio can survive.
        if let free = remainingSpace(clipsDirectory), free < duration * 25_000 + 65_536 {
            saveFailure("Not enough disk space for audio.")
            return
        }
        let output = clipURL(extension: "m4a")
        currentSave = output
        isSaving = true; saveProgress = 0; saveStarted = Date(); saveNotice = nil; justSaved = false
        let expectedScreen = screen != nil || (!archived && screenEnabled)
        let videoGroup = DispatchGroup()
        let snapshotBox = ScreenSnapshotBox()
        if screen != nil { ClipLibrary.shared.screenExports.insert(output) }
        engine.saveLast(seconds: seconds, to: output, progress: { [weak self] fraction in
            DispatchQueue.main.async {
                guard let self, self.currentSave == output else { return }
                self.saveProgress = fraction
            }
        }, snapshotReady: { [weak self] host, duration in
            DispatchQueue.main.async { self?.saveDuration = duration }
            guard let screen, let host else { return }
            videoGroup.enter()
            screen.snapshot(audioEnd: Double(host) / 1_000_000_000, duration: duration) { result in
                snapshotBox.set(result)
                videoGroup.leave()
            }
        }) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                if case .success = result {
                    self.lastSaved = output
                    self.latestSummary = timeLabel(Int(self.saveDuration)) + " audio only"
                    ClipLibrary.shared.refresh()
                    if self.automaticallyTranscribe { ClipLibrary.shared.enqueueAutomaticTranscription(output) }
                    if screen != nil { self.saveProgress = 1 }
                }
            }
            videoGroup.notify(queue: .main) {
                Task { @MainActor in
                    guard let self else { return }
                    defer {
                        ClipLibrary.shared.screenExports.remove(output)
                        self.currentSave = nil
                        self.isSaving = false
                    }
                    if case .failure(let error) = result {
                        if case .success(let snapshot) = snapshotBox.get() { try? FileManager.default.removeItem(at: snapshot.directory) }
                        self.saveFailure("Could not save audio. " + error.localizedDescription)
                        return
                    }
                    var message = "Saved " + self.latestSummary
                    if let snapshotResult = snapshotBox.get() {
                        do {
                            let snapshot = try snapshotResult.get()
                            if let free = self.remainingSpace(self.clipsDirectory),
                               free < Int64(snapshot.captionDuration * Double(ScreenReplay.bitRate / 8 + 25_000)) {
                                try? FileManager.default.removeItem(at: snapshot.directory)
                                throw ReplayError.message("Not enough disk space for video.")
                            }
                            try await ScreenReplay.export(snapshot, audio: output, destination: output.appendingPathExtension("mov"))
                            let saved = ReplayTimeline(session: engine.sessionID, end: snapshot.audioEnd, available: self.saveDuration,
                                                       requested: seconds, paused: archived || self.hasFrozenHistory, gaps: [], video: snapshot.intervals)
                            self.latestSummary = saved.summary
                            message = "Saved " + saved.summary
                            do {
                                try CaptionFiles.writeTiming(ScreenCaptionTiming(version: 1, audioOffset: snapshot.captionOffset, duration: snapshot.captionDuration), for: output)
                                try CaptionFiles.synchronize(for: output)
                            } catch { message = "Clip saved. Captions unavailable." }
                            ClipLibrary.shared.refresh()
                        } catch {
                            self.saveFailure("Audio saved, but screen replay failed. " + error.localizedDescription)
                            return
                        }
                    } else if expectedScreen {
                        self.saveFailure("Audio saved. Screen history was unavailable.")
                        return
                    }
                    if archived, self.previous?.engine === engine { self.discardPrevious() }
                    self.showNotice(message)
                    self.justSaved = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                        if self?.lastSaved == output { self?.justSaved = false }
                    }
                }
            }
        }
    }

    #if REPLAY_TESTING
    var audioCaptureForTest: CaptureEngine? { capture }
    func configureScreenSaveTest(capture: CaptureEngine, screen: ScreenReplay?) { self.capture = capture; self.screenReplay = screen; self.screenState = screen == nil ? .off : .recording; self.isRunning = true; self.availableSeconds = capture.availableSeconds; refreshTimeline() }
    func archiveHistoryTest() -> Bool { archiveHistory() }
    func failScreenReplayTest(_ error: Error) { screenCaptureFailed(error) }
    #endif

    func setLogin(_ enabled: Bool) {
        settingsNotice = nil
        do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; launchAtLogin = SMAppService.mainApp.status == .enabled }
        catch { self.settingsNotice = "Could not change login setting: \(error.localizedDescription)"; launchAtLogin = SMAppService.mainApp.status == .enabled }
    }
    func shutdown() {
        permissionTimer?.invalidate()
        previous?.screen?.stopAndWait(); frozenScreen?.stopAndWait()
        let screen = screenReplay; screenReplay = nil; screenGeneration &+= 1
        screen?.stopAndWait()
        do { try ScreenReplay.clearAbandoned() } catch { self.error = "Could not clear temporary screen history: \(error.localizedDescription)" }
        stop()
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        if let terminateObserver { NSWorkspace.shared.notificationCenter.removeObserver(terminateObserver) }
    }
}
