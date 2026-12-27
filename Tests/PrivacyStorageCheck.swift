import Foundation
import CoreMedia
import CoreVideo
import ScreenCaptureKit

@main struct PrivacyStorageCheck {
    @MainActor static func main() async throws {
        try checkFrameStatusFiltering()
        try checkStorageMeasurementAndSafeCleanup()
        checkExclusionLogicAndPersistence()
        try await checkFailClosedAndLowDiskInModel()
        print("Privacy, exclusions, storage cleanup, and frame filtering checks passed")
    }

    private static func makeSample(time: Double, statusRaw: Int?) -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        precondition(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel) == kCVReturnSuccess)
        var desc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel!, formatDescriptionOut: &desc)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 15),
                                        presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 48_000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel!,
                                                 formatDescription: desc!, sampleTiming: &timing, sampleBufferOut: &sample)
        if let statusRaw,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sample!, createIfNecessary: true) as? [NSMutableDictionary],
           let dict = attachments.first {
            dict[SCStreamFrameInfo.status.rawValue] = statusRaw
        }
        return sample!
    }

    private static func checkFrameStatusFiltering() throws {
        precondition(ScreenReplay.isCompleteFrame(makeSample(time: 1.0, statusRaw: nil)))
        precondition(ScreenReplay.isCompleteFrame(makeSample(time: 1.0, statusRaw: SCFrameStatus.complete.rawValue)))
        precondition(!ScreenReplay.isCompleteFrame(makeSample(time: 1.0, statusRaw: SCFrameStatus.idle.rawValue)))
        precondition(!ScreenReplay.isCompleteFrame(makeSample(time: 1.0, statusRaw: SCFrameStatus.blank.rawValue)))
        precondition(!ScreenReplay.isCompleteFrame(makeSample(time: 1.0, statusRaw: SCFrameStatus.suspended.rawValue)))
        precondition(!ScreenReplay.isCompleteFrame(makeSample(time: 1.0, statusRaw: 999)), "Unknown status must fail closed")

        let replay = try ScreenReplay(minutes: 1) { error in fatalError("Unexpected screen error: \(error)") }
        defer { replay.stopAndWait() }
        replay.configureTest(width: 64, height: 64)
        replay.feedTest(makeSample(time: 10.0, statusRaw: SCFrameStatus.idle.rawValue))
        replay.feedTest(makeSample(time: 10.2, statusRaw: SCFrameStatus.blank.rawValue))
        precondition(replay.bytesTest() == 0, "Idle and blank frames must not start a writer or write bytes")
        replay.feedTest(makeSample(time: 10.5, statusRaw: SCFrameStatus.complete.rawValue))
        replay.rotateTest(at: 11.0)
        // Wait for rotation finish
        let exp = DispatchSemaphore(value: 0)
        replay.readCoverage { _ in exp.signal() }
        _ = exp.wait(timeout: .now() + 5)
        precondition(replay.bytesTest() > 0, "Complete frame must be encoded")
    }

    private static func checkStorageMeasurementAndSafeCleanup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("replay-storage-check-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let screenRoot = root.appendingPathComponent("ScreenReplay", isDirectory: true)
        let clipsDir = root.appendingPathComponent("Clips", isDirectory: true)
        let outsideDir = root.appendingPathComponent("OutsideSecret", isDirectory: true)
        let activeSession = screenRoot.appendingPathComponent("session-active", isDirectory: true)
        let pausedSession = screenRoot.appendingPathComponent("session-paused", isDirectory: true)
        let staleExport = screenRoot.appendingPathComponent("export-stale", isDirectory: true)
        let symlinkSession = screenRoot.appendingPathComponent("session-link", isDirectory: true)

        for dir in [activeSession, pausedSession, staleExport, clipsDir, outsideDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data(repeating: 1, count: 4000).write(to: activeSession.appendingPathComponent("a.mov"))
        try Data(repeating: 2, count: 6000).write(to: pausedSession.appendingPathComponent("b.mov"))
        try Data(repeating: 3, count: 2500).write(to: staleExport.appendingPathComponent("c.mov"))
        let outsideFile = outsideDir.appendingPathComponent("keep.txt")
        let outsideBytes = Data("do not delete via symlink".utf8)
        try outsideBytes.write(to: outsideFile)
        try fm.createSymbolicLink(at: symlinkSession, withDestinationURL: outsideDir)

        let clipA = clipsDir.appendingPathComponent("Replay 2026-12-27_10-00-00-AAAAAA.m4a")
        let clipACompanion = clipsDir.appendingPathComponent("Replay 2026-12-27_10-00-00-AAAAAA.m4a.mov")
        let clipB = clipsDir.appendingPathComponent("Replay 2026-12-27_10-05-00-BBBBBB.mov")
        let dataA = Data(repeating: 7, count: 5000)
        let dataAComp = Data(repeating: 8, count: 7000)
        let dataB = Data(repeating: 9, count: 3000)
        try dataA.write(to: clipA)
        try dataAComp.write(to: clipACompanion)
        try dataB.write(to: clipB)

        let before = StorageUsage.measure(screenRoot: screenRoot, activeScreenDirectory: activeSession, clipsDirectory: clipsDir)
        precondition(before.rollingScreenBytes == 4000, "Got \(before.rollingScreenBytes)")
        precondition(before.pausedScreenBytes == 8500, "Got \(before.pausedScreenBytes)")
        precondition(before.savedClipsBytes == 15000, "Got \(before.savedClipsBytes)")
        precondition(before.savedClipCount == 2, "Companion .m4a.mov must not double-count clips: \(before.savedClipCount)")

        let freed = try StorageUsage.clearScreenCache(screenRoot: screenRoot, preserving: [activeSession])
        precondition(freed == 8500, "Expected 8500 freed, got \(freed)")
        precondition(fm.fileExists(atPath: activeSession.appendingPathComponent("a.mov").path))
        precondition(!fm.fileExists(atPath: pausedSession.path))
        precondition(!fm.fileExists(atPath: staleExport.path))
        let readOutside = try Data(contentsOf: outsideFile)
        let readA = try Data(contentsOf: clipA)
        let readAComp = try Data(contentsOf: clipACompanion)
        let readB = try Data(contentsOf: clipB)
        precondition(readOutside == outsideBytes, "Symlink target must never be deleted")
        precondition(readA == dataA)
        precondition(readAComp == dataAComp)
        precondition(readB == dataB)
    }

    private static func checkExclusionLogicAndPersistence() {
        let suiteName = "replay.exclusions.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let apps = [
            ExcludedApp(bundleIdentifier: "com.1password.1password", name: "1Password"),
            ExcludedApp(bundleIdentifier: "COM.1PASSWORD.1PASSWORD", name: "Duplicate"),
            ExcludedApp(bundleIdentifier: "com.apple.MobileSMS", name: "Messages"),
        ]
        ScreenExclusions.save(apps, to: defaults)
        let loaded = ScreenExclusions.load(from: defaults)
        precondition(loaded.count == 2 && loaded[0].name == "1Password" && loaded[1].name == "Messages")

        let excluded = ScreenExclusions.normalizedBundleIDs(loaded)
        precondition(ScreenExclusions.missingRunningApps(
            excluded: excluded,
            running: [RunningAppIdentity(pid: 100, bundleIdentifier: "com.apple.finder")],
            shareablePIDs: [100]
        ).isEmpty)
        precondition(ScreenExclusions.missingRunningApps(
            excluded: excluded,
            running: [
                RunningAppIdentity(pid: 201, bundleIdentifier: "com.1password.1password"),
                RunningAppIdentity(pid: 100, bundleIdentifier: "com.apple.finder"),
            ],
            shareablePIDs: [201, 100]
        ).isEmpty)
        // Multi-instance check: instance 1 (pid 201) is shareable, newly launched instance 2 (pid 202) is missing.
        let missing = ScreenExclusions.missingRunningApps(
            excluded: excluded,
            running: [
                RunningAppIdentity(pid: 201, bundleIdentifier: "com.1password.1password"),
                RunningAppIdentity(pid: 202, bundleIdentifier: "com.1password.1password"),
                RunningAppIdentity(pid: 300, bundleIdentifier: "com.apple.mobilesms"),
            ],
            shareablePIDs: [201, 300]
        )
        precondition(missing == [RunningAppIdentity(pid: 202, bundleIdentifier: "com.1password.1password")],
                     "Missing second instance of excluded app must trigger fail-closed")
    }

    @MainActor private static func checkFailClosedAndLowDiskInModel() async throws {
        UserDefaults.standard.removeObject(forKey: ScreenExclusions.defaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: ScreenExclusions.defaultsKey) }
        let model = ReplayModel()
        model.setAudioEnabled(false)
        model.setScreenEnabled(true)
        model.hasScreenAccess = { true }

        var failLowDisk = true
        var startCalls = 0
        model.beginScreenStream = { _ in
            startCalls += 1
            if failLowDisk { throw ScreenReplayError.lowDiskSpace }
        }
        model.isRunning = true
        model.checkScreenReplay(now: 100)
        try await waitUntil {
            if case .paused = model.screenState { return true }
            return false
        }
        precondition(model.screenUnavailable)
        precondition(model.status == .paused, "Screen-only low-disk pause must show paused, not reconnecting")
        // Must NOT auto-retry even far in the future when paused for low disk.
        model.checkScreenReplay(now: 10_000)
        try await Task.sleep(for: .milliseconds(50))
        precondition(startCalls == 1, "Low disk pause must stop automatic retry loop")

        // Explicit user retry should resume once space is free.
        failLowDisk = false
        var appliedSets: [Set<String>] = []
        var failExclusion = false
        var failDeclined = false
        model.updateScreenExclusions = { _, ids in
            appliedSets.append(ids)
            if failDeclined { throw NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue) }
            if failExclusion { throw ScreenReplayError.exclusionUnavailable("test filter failure") }
        }
        model.retryScreenReplay()
        try await waitUntil { model.screenState == .recording }
        precondition(startCalls == 2)

        // Adding an excluded app while healthy updates the active stream.
        model.addExcludedApp(ExcludedApp(bundleIdentifier: " com.1password.1password ", name: "1Password"))
        try await waitUntil { appliedSets.count == 1 }
        precondition(appliedSets[0] == ["com.1password.1password"])
        precondition(model.screenState == .recording)

        // clearScreenCache must block watchdog/saves while running, then restart screen capture cleanly.
        model.availableSeconds = 5
        model.clearScreenCache()
        precondition(model.isClearingCache && !model.canSave)
        model.checkScreenReplay(now: 10_000)
        try await waitUntil { !model.isClearingCache && model.screenState == .recording }
        precondition(startCalls == 3, "clearScreenCache should restart exactly once after cleanup completes")

        // Permission loss during an exclusion update must route to .needsAccess (still fail-closed).
        failDeclined = true
        model.addExcludedApp(ExcludedApp(bundleIdentifier: "com.apple.Notes", name: "Notes"))
        try await waitUntil { model.screenState == .needsAccess }
        failDeclined = false
        model.retryScreenReplay()
        try await waitUntil { model.screenState == .recording }

        // Filter update failure must fail closed immediately into .paused.
        failExclusion = true
        model.addExcludedApp(ExcludedApp(bundleIdentifier: "com.apple.MobileSMS", name: "Messages"))
        try await waitUntil {
            if case .paused(let reason) = model.screenState { return reason.contains("test filter failure") }
            return false
        }
        precondition(model.screenUnavailable && model.status == .paused)
        // Must not silently auto-retry after a fail-closed exclusion pause.
        let callsBeforeWait = startCalls
        model.checkScreenReplay(now: 20_000)
        try await Task.sleep(for: .milliseconds(50))
        precondition(startCalls == callsBeforeWait)
    }

    @MainActor private static func waitUntil(_ check: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<200 {
            if check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        fatalError("Condition timed out")
    }
}
