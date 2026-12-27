import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import Synchronization

/// The Core Audio and microphone callbacks only copy samples into bounded SPSC
/// queues. Conversion, buffering and compression happen on the writer queue.
final class CaptureEngine {
    struct ResumeState {
        let store: HybridBuffer
        let endHostNanoseconds: UInt64?
        let preferIndependent: Bool
    }
    private var tap: AudioObjectID = 0
    private var aggregate: AudioDeviceID = 0
    private var ioProc: AudioDeviceIOProcID?
    private let microphone = AVAudioEngine()
    private var synchronizedInput: SynchronizedInput?
    private var synchronizedPCM: AVAudioPCMBuffer?
    private var synchronizedOutput: AVAudioPCMBuffer?
    private var synchronizedConverter: AVAudioConverter?
    private let fallbackToIndependent = Atomic<Bool>(false)
    private let usingSynchronized = Atomic<Bool>(false)
    private var systemConverter: AVAudioConverter?
    private var systemInput: AVAudioPCMBuffer?
    private var systemOutput: AVAudioPCMBuffer?
    private var micConverter: AVAudioConverter?
    private var micInput: AVAudioPCMBuffer?
    private var micOutput: AVAudioPCMBuffer?
    private lazy var systemRing = AudioRing(capacity: 262_144)
    private lazy var systemRightRing = AudioRing(capacity: 262_144)
    private lazy var micRing = AudioRing(capacity: 262_144)
    private lazy var convertedMic = AudioRing(capacity: 262_144)
    private lazy var convertedSystemLeft = AudioRing(capacity: 262_144)
    private lazy var convertedSystemRight = AudioRing(capacity: 262_144)
    private let writer = DispatchQueue(label: "Replay.writer", qos: .userInitiated)
    private var drainTimer: DispatchSourceTimer?
    private var store: HybridBuffer?
    private let active = Atomic<Bool>(false)
    private let bufferedSeconds = Atomic<Int>(0)
    private let systemOverflow = Atomic<Bool>(false)
    private let micFormatChanged = Atomic<Bool>(false)
    private let micOverflow = Atomic<Bool>(false)
    private let reportedFailure = Atomic<Bool>(false)
    private let freshAudio = Atomic<Bool>(false)
    private let lastSystemFrame = Atomic<UInt64>(0)
    private let lastMicFrame = Atomic<UInt64>(0)
    private let firstSystemHost = Atomic<UInt64>(0)
    private let firstMicHost = Atomic<UInt64>(0)
    private let missingTimestamp = Atomic<Bool>(false)
    private var alignmentPrepared = false
    private var alignmentStartNanoseconds: UInt64?
    private var segmentFrames: Int64 = 0
    private var previousEndNanoseconds: UInt64?
    private var drift = ClockDriftCorrector()
    private var discardSystem = 0
    private var discardMic = 0
    private var startTime: UInt64 = 0
    private var inputDevice: AudioObjectID = 0
    private var outputDevice: AudioObjectID = 0
    private let minutes: Int
    private let initialMode: BufferMode
    private let failed: (String) -> Void
    private var micInstalled = false
    private var micConfigurationObserver: NSObjectProtocol?
    private let deviceListenerQueue = DispatchQueue(label: "Replay.device-changes")
    private var deviceListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var micStride = 1
    private var systemScratch = [Float](repeating: 0, count: 8192)
    private var systemRightScratch = [Float](repeating: 0, count: 8192)
    private var micScratch = [Float](repeating: 0, count: 8192)
    private var alignedMicScratch = [Float](repeating: 0, count: 8192)
    private var outputRate: Double = 0

    init(minutes: Int, mode: BufferMode = .defaultMode, failed: @escaping (String) -> Void) throws { self.minutes = minutes; self.initialMode = mode; self.failed = failed }

    func start(resuming: ResumeState? = nil, cancelled: () -> Bool = { false }) throws {
        store = resuming?.store
        previousEndNanoseconds = resuming?.endHostNanoseconds
        do {
            inputDevice = try defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
            outputDevice = try defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
            if resuming?.preferIndependent != true {
                do {
                    try startSynchronized(cancelled: cancelled)
                    installDeviceListeners()
                    return
                } catch {
                    _ = stop(preserveBuffer: resuming != nil)
                    if cancelled() { throw ReplayError.message("Capture start cancelled") }
                    previousEndNanoseconds = resuming?.endHostNanoseconds
                }
            }
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            description.name = "Replay system audio"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            try check(AudioHardwareCreateProcessTap(description, &tap), "Create system audio tap")
            let options: [String: Any] = [
                kAudioAggregateDeviceNameKey as String: "Replay Capture",
                kAudioAggregateDeviceUIDKey as String: "local.audio-replay.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey as String: true,
                kAudioAggregateDeviceIsStackedKey as String: false,
                kAudioAggregateDeviceTapListKey as String: [[kAudioSubTapUIDKey as String: description.uuid.uuidString]]
            ]
            try check(AudioHardwareCreateAggregateDevice(options as CFDictionary, &aggregate), "Create audio capture device")
            var stream = AudioStreamBasicDescription()
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat, mScope: kAudioObjectPropertyScopeInput, mElement: 0)
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioObjectGetPropertyData(aggregate, &address, 0, nil, &size, &stream), "Read audio format")
            guard stream.mSampleRate > 0, stream.mChannelsPerFrame == 2, stream.mBitsPerChannel == 32,
                  stream.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { throw ReplayError.message("Unsupported system audio format") }
            outputRate = store?.sampleRate ?? 48_000
            if store == nil { store = try HybridBuffer(mode: initialMode, minutes: minutes) }
            // Initialize lazy fallback queues before their producer callbacks can run.
            _ = systemRing; _ = systemRightRing; _ = micRing; _ = convertedMic
            try prepareSystemBuffers(sampleRate: stream.mSampleRate, targetRate: outputRate)
            try prepareMic(targetRate: outputRate)
            try check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregate, nil) { [weak self] _, input, inputTime, _, _ in
                self?.receiveSystem(input, time: inputTime)
            }, "Create audio callback")
            let now = DispatchTime.now().uptimeNanoseconds
            startTime = now
            lastSystemFrame.store(now, ordering: .relaxed)
            lastMicFrame.store(now, ordering: .relaxed)
            active.store(true, ordering: .releasing)
            startWriter()
            microphone.prepare()
            if cancelled() { throw ReplayError.message("Capture start cancelled") }
            try microphone.start()
            if cancelled() { throw ReplayError.message("Capture start cancelled") }
            try check(AudioDeviceStart(aggregate, ioProc), "Start system audio capture")
            micConfigurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: microphone, queue: nil) { [weak self] _ in
                guard let self, self.active.load(ordering: .acquiring) else { return }
                self.report("Microphone configuration changed. Reconnecting.")
            }
            installDeviceListeners()
        } catch { _ = stop(preserveBuffer: resuming != nil); throw error }
    }

    private func startSynchronized(cancelled: () -> Bool) throws {
        let input = try SynchronizedInput(inputDevice: inputDevice)
        synchronizedInput = input
        outputRate = store?.sampleRate ?? 48_000
        guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_3_0_B) else { throw ReplayError.message("Audio channel layout unavailable") }
        let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.sampleRate, interleaved: false, channelLayout: layout)
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate, interleaved: false, channelLayout: layout)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 8192) else { throw ReplayError.message("Synchronized audio buffer unavailable") }
        synchronizedPCM = pcm
        if input.sampleRate != outputRate {
            let capacity = Int(ceil(8192 * outputRate / input.sampleRate)) + 128
            guard capacity <= 262_144, let converter = AVAudioConverter(from: source, to: target),
                  let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(capacity)) else {
                throw ReplayError.message("Synchronized audio resampling unavailable")
            }
            synchronizedConverter = converter
            synchronizedOutput = output
        }
        if store == nil { store = try HybridBuffer(mode: initialMode, minutes: minutes) }
        startTime = DispatchTime.now().uptimeNanoseconds
        active.store(true, ordering: .releasing)
        startWriter()
        if cancelled() { throw ReplayError.message("Capture start cancelled") }
        try input.start()
        usingSynchronized.store(true, ordering: .releasing)
    }

    private func installDeviceListeners() {
        func add(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ message: String, defaultSelector: AudioObjectPropertySelector? = nil, expectedDevice: AudioObjectID = 0) {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
            guard AudioObjectHasProperty(device, &address) else { return }
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.active.load(ordering: .acquiring) else { return }
                if let defaultSelector {
                    guard let current = try? self.defaultDevice(defaultSelector), current != expectedDevice else { return }
                }
                self.report(message)
            }
            if AudioObjectAddPropertyListenerBlock(device, &address, deviceListenerQueue, block) == noErr {
                deviceListeners.append((device, address, block))
            }
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        add(system, kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, "Default microphone changed. Reconnecting.", defaultSelector: kAudioHardwarePropertyDefaultInputDevice, expectedDevice: inputDevice)
        add(system, kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, "Audio output changed. Reconnecting.", defaultSelector: kAudioHardwarePropertyDefaultOutputDevice, expectedDevice: outputDevice)
        add(inputDevice, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, "Microphone sample rate changed. Reconnecting.")
        add(inputDevice, kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput, "Microphone channels changed. Reconnecting.")
        if outputDevice != inputDevice {
            add(outputDevice, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, "Output sample rate changed. Reconnecting.")
        }
    }

    private func removeDeviceListeners() {
        for (device, original, block) in deviceListeners {
            var address = original
            AudioObjectRemovePropertyListenerBlock(device, &address, deviceListenerQueue, block)
        }
        deviceListeners.removeAll()
    }

    private func prepareSystemBuffers(sampleRate: Double, targetRate: Double) throws {
        guard sampleRate > 0, sampleRate.isFinite else { throw ReplayError.message("System audio sample rate unavailable") }
        guard sampleRate != targetRate else { return }
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 2, interleaved: false),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 8192),
              let converter = AVAudioConverter(from: source, to: target) else { throw ReplayError.message("Cannot convert system audio sample rate") }
        let capacity = Int(ceil(8192 * targetRate / sampleRate)) + 128
        guard capacity <= 262_144, let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(capacity)) else {
            throw ReplayError.message("System audio conversion buffer unavailable")
        }
        _ = convertedSystemLeft; _ = convertedSystemRight
        systemInput = input; systemOutput = output; systemConverter = converter
    }

    private func prepareMic(targetRate: Double) throws {
        let node = microphone.inputNode
        let native = node.outputFormat(forBus: 0)
        guard native.commonFormat == .pcmFormatFloat32 else { throw ReplayError.message("Microphone format is unavailable") }
        try prepareMicBuffers(sampleRate: native.sampleRate, channels: native.channelCount, interleaved: native.isInterleaved, targetRate: targetRate)
        node.installTap(onBus: 0, bufferSize: 2048, format: native) { [weak self] buffer, time in
            guard let self, self.active.load(ordering: .acquiring), !self.hasFailure else { return }
            guard buffer.format.sampleRate == native.sampleRate,
                  buffer.format.channelCount == native.channelCount,
                  buffer.format.isInterleaved == native.isInterleaved,
                  let channel = buffer.floatChannelData?[0] else {
                self.micFormatChanged.store(true, ordering: .releasing)
                return
            }
            guard time.isHostTimeValid, time.hostTime != 0 else { self.missingTimestamp.store(true, ordering: .releasing); return }
            if !self.micRing.push(channel, count: Int(buffer.frameLength), stride: self.micStride) {
                self.micOverflow.store(true, ordering: .releasing)
            } else {
                if self.firstMicHost.load(ordering: .relaxed) == 0 {
                    _ = self.firstMicHost.compareExchange(expected: 0, desired: time.hostTime, ordering: .acquiringAndReleasing)
                }
            }
            self.lastMicFrame.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
        }
        micInstalled = true
    }

    private func prepareMicBuffers(sampleRate: Double, channels: AVAudioChannelCount, interleaved: Bool, targetRate: Double) throws {
        guard sampleRate > 0, channels > 0,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false),
              let input = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 8192) else { throw ReplayError.message("Microphone format is unavailable") }
        micStride = interleaved ? Int(channels) : 1
        micInput = input
        if sampleRate != targetRate {
            let capacity = Int(ceil(8192 * targetRate / sampleRate)) + 128
            guard capacity <= 262_144, let converter = AVAudioConverter(from: mono, to: target),
                  let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(capacity)) else {
                throw ReplayError.message("Cannot convert microphone sample rate")
            }
            micConverter = converter
            micOutput = output
        }
    }

    private func receiveSystem(_ input: UnsafePointer<AudioBufferList>, time: UnsafePointer<AudioTimeStamp>) {
        guard active.load(ordering: .acquiring), !hasFailure else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first, let data = first.mData, first.mDataByteSize > 0 else { return }
        let host = time.pointee.mHostTime
        guard time.pointee.mFlags.contains(.hostTimeValid), host != 0 else { missingTimestamp.store(true, ordering: .releasing); return }
        let left: UnsafePointer<Float>
        let right: UnsafePointer<Float>
        let stride: Int
        let count: Int
        if first.mNumberChannels == 2 {
            stride = 2
            count = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * stride)
            left = UnsafePointer(data.assumingMemoryBound(to: Float.self))
            right = left.advanced(by: 1)
        } else if first.mNumberChannels == 1, buffers.count >= 2,
                  buffers[1].mNumberChannels == 1, let second = buffers[1].mData,
                  buffers[1].mDataByteSize == first.mDataByteSize {
            stride = 1
            count = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            left = UnsafePointer(data.assumingMemoryBound(to: Float.self))
            right = UnsafePointer(second.assumingMemoryBound(to: Float.self))
        } else {
            systemOverflow.store(true, ordering: .releasing); return
        }
        let leftOK = systemRing.push(left, count: count, stride: stride)
        let rightOK = systemRightRing.push(right, count: count, stride: stride)
        if !leftOK || !rightOK {
            systemOverflow.store(true, ordering: .releasing)
        } else if firstSystemHost.load(ordering: .relaxed) == 0 {
            _ = firstSystemHost.compareExchange(expected: 0, desired: host, ordering: .acquiringAndReleasing)
        }
        lastSystemFrame.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
    }

    private func startWriter() {
        let timer = DispatchSource.makeTimerSource(queue: writer)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.drain() }
        drainTimer = timer
        timer.resume()
    }

    private func drain() {
        guard active.load(ordering: .acquiring), !hasFailure else { return }
        if let synchronizedInput { drainSynchronized(synchronizedInput); return }
        if micFormatChanged.load(ordering: .acquiring) { report("Microphone format changed. Reconnecting."); return }
        if missingTimestamp.load(ordering: .acquiring) { report("Audio timing information is unavailable; cannot synchronize sources."); return }
        if systemOverflow.load(ordering: .acquiring) || micOverflow.load(ordering: .acquiring) {
            report("Audio capture could not keep up; recording stopped to avoid a broken clip.")
            return
        }
        if let converter = systemConverter, let input = systemInput, let output = systemOutput, let channels = input.floatChannelData {
            while true {
                let frames = min(Int(input.frameCapacity), systemRing.available(), systemRightRing.available())
                guard frames > 0 else { break }
                let leftCount = systemRing.pop(into: channels[0], maximum: frames)
                let rightCount = systemRightRing.pop(into: channels[1], maximum: frames)
                guard leftCount == frames, rightCount == frames else { report("System audio conversion lost synchronization"); return }
                input.frameLength = AVAudioFrameCount(frames)
                var supplied = false, error: NSError?
                let result = converter.convert(to: output, error: &error) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true; status.pointee = .haveData; return input
                }
                if let error { report("System audio conversion failed: \(error.localizedDescription)"); return }
                if result == .error { report("System audio conversion failed"); return }
                if output.frameLength > 0, let converted = output.floatChannelData {
                    let count = Int(output.frameLength)
                    let leftOK = convertedSystemLeft.push(converted[0], count: count)
                    let rightOK = convertedSystemRight.push(converted[1], count: count)
                    if !leftOK || !rightOK { report("System audio conversion buffer overflowed"); return }
                }
            }
        }
        let systemLeft = systemConverter == nil ? systemRing : convertedSystemLeft
        let systemRight = systemConverter == nil ? systemRightRing : convertedSystemRight
        guard let micInput, let micData = micInput.floatChannelData?[0] else { report("Microphone buffer unavailable"); return }
        while micRing.available() > 0 {
            let frames = micRing.pop(into: micData, maximum: Int(micInput.frameCapacity))
            guard frames > 0 else { break }
            micInput.frameLength = AVAudioFrameCount(frames)
            if let converter = micConverter, let output = micOutput {
                var supplied = false
                var error: NSError?
                let result = converter.convert(to: output, error: &error) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true; status.pointee = .haveData; return micInput
                }
                if let error { report("Microphone conversion failed: \(error.localizedDescription)"); return }
                if result == .error { report("Microphone conversion failed"); return }
                if output.frameLength > 0, let converted = output.floatChannelData?[0],
                   !convertedMic.push(converted, count: Int(output.frameLength)) { report("Microphone buffer overflowed"); return }
            } else if !convertedMic.push(micData, count: frames) { report("Microphone buffer overflowed"); return }
        }
        if !alignmentPrepared {
            let systemHost = firstSystemHost.load(ordering: .acquiring)
            let micHost = firstMicHost.load(ordering: .acquiring)
            guard systemHost != 0, micHost != 0 else { return }
            let difference = systemHost > micHost ? systemHost - micHost : micHost - systemHost
            let seconds = Double(AudioConvertHostTimeToNanos(difference)) / 1_000_000_000
            guard seconds < 5 else { report("Audio sources started too far apart to synchronize."); return }
            let offset = Int((seconds * outputRate).rounded())
            if systemHost < micHost { discardSystem = offset } else { discardMic = offset }
            let startNanoseconds = AudioConvertHostTimeToNanos(max(systemHost, micHost))
            guard prepareTimeline(startNanoseconds) else { return }
        }
        if discardSystem > 0 {
            let availableStereo = min(systemLeft.available(), systemRight.available())
            let dropped = systemScratch.withUnsafeMutableBufferPointer { systemLeft.pop(into: $0.baseAddress!, maximum: min(discardSystem, $0.count, availableStereo)) }
            let droppedRight = systemRightScratch.withUnsafeMutableBufferPointer { systemRight.pop(into: $0.baseAddress!, maximum: dropped) }
            guard droppedRight == dropped else { report("Stereo audio buffer synchronization failed"); return }
            discardSystem -= dropped
        }
        if discardMic > 0 {
            let dropped = micScratch.withUnsafeMutableBufferPointer { convertedMic.pop(into: $0.baseAddress!, maximum: min(discardMic, $0.count)) }
            discardMic -= dropped
        }
        guard discardSystem == 0, discardMic == 0 else { return }
        // A slow adaptive correction keeps independent hardware clocks aligned.
        while true {
            let availableSystem = min(systemLeft.available(), systemRight.available())
            let availableMic = convertedMic.available()
            let frames = ClockDriftCorrector.blockSize(microphoneQueued: availableMic, systemQueued: availableSystem)
            if frames < 1024 {
                if availableSystem > Int(outputRate * 0.5) && availableMic == 0 {
                    report("Microphone audio fell behind; recording stopped to avoid missing speech.")
                }
                break
            }
            let correction = drift.correction(microphoneQueued: availableMic, systemQueued: availableSystem, frames: frames)
            let inputFrames = frames + correction
            let systemCount = systemScratch.withUnsafeMutableBufferPointer { systemLeft.pop(into: $0.baseAddress!, maximum: frames) }
            let systemRightCount = systemRightScratch.withUnsafeMutableBufferPointer { systemRight.pop(into: $0.baseAddress!, maximum: frames) }
            let micCount = micScratch.withUnsafeMutableBufferPointer { convertedMic.pop(into: $0.baseAddress!, maximum: inputFrames) }
            guard systemCount == frames, systemRightCount == frames, micCount == inputFrames else { report("Audio buffer synchronization failed"); return }
            ClockDriftCorrector.resample(input: micScratch, inputCount: inputFrames, output: &alignedMicScratch, outputCount: frames)
            guard !hasFailure else { return }
            do {
                try systemScratch.withUnsafeBufferPointer { left in
                    try systemRightScratch.withUnsafeBufferPointer { right in
                        try alignedMicScratch.withUnsafeBufferPointer { mic in
                            try store?.append(systemLeft: left.baseAddress!, systemRight: right.baseAddress!, microphone: mic.baseAddress!, count: frames)
                        }
                    }
                }
            }
            catch { report("Audio buffer failed: \(error.localizedDescription)"); return }
            freshAudio.store(true, ordering: .releasing)
            segmentFrames += Int64(frames)
            if let store { bufferedSeconds.store(store.availableSeconds, ordering: .relaxed) }
        }
    }

    private func prepareTimeline(_ startNanoseconds: UInt64) -> Bool {
        if let previousEndNanoseconds, startNanoseconds > previousEndNanoseconds {
            let gapSeconds = Double(startNanoseconds - previousEndNanoseconds) / 1_000_000_000
            guard gapSeconds <= 10 else { report("The interruption was too long to resume safely. Save the preserved history."); return false }
            do { try store?.appendSilence(frames: Int((gapSeconds * outputRate).rounded())) }
            catch { report("Could not preserve the interrupted timeline: \(error.localizedDescription)"); return false }
        }
        previousEndNanoseconds = nil
        alignmentStartNanoseconds = startNanoseconds
        alignmentPrepared = true
        return true
    }

    private func drainSynchronized(_ input: SynchronizedInput) {
        if let issue = input.issue {
            fallbackToIndependent.store(true, ordering: .releasing)
            report(issue)
            return
        }
        guard let pcm = synchronizedPCM else { report("Synchronized audio buffer unavailable"); return }
        if !alignmentPrepared {
            let start = input.firstHostNanoseconds
            guard start != 0, prepareTimeline(start) else { return }
        }
        while !hasFailure && input.pull(into: pcm) > 0 {
            let source: AVAudioPCMBuffer
            if let converter = synchronizedConverter, let output = synchronizedOutput {
                var supplied = false, error: NSError?
                let result = converter.convert(to: output, error: &error) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true; status.pointee = .haveData; return pcm
                }
                if let error { report("Synchronized conversion failed: \(error.localizedDescription)"); return }
                if result == .error { report("Synchronized conversion failed"); return }
                source = output
            } else { source = pcm }
            guard source.frameLength > 0, let channels = source.floatChannelData else { continue }
            let frames = Int(source.frameLength)
            guard !hasFailure else { return }
            do { try store?.append(systemLeft: channels[1], systemRight: channels[2], microphone: channels[0], count: frames) }
            catch { report("Audio buffer failed: \(error.localizedDescription)"); return }
            freshAudio.store(true, ordering: .releasing)
            segmentFrames += Int64(frames)
            if let store { bufferedSeconds.store(store.availableSeconds, ordering: .relaxed) }
        }
    }

    var hasFreshAudio: Bool { freshAudio.load(ordering: .acquiring) }
    var availableSeconds: Int { bufferedSeconds.load(ordering: .relaxed) }
    var usesSynchronizedInput: Bool { usingSynchronized.load(ordering: .acquiring) }
    var hasFailure: Bool { reportedFailure.load(ordering: .acquiring) }
    func setRetention(minutes: Int) { writer.async { [weak self] in do { try self?.store?.setRetention(minutes: minutes) } catch { self?.report("Could not change history: \(error.localizedDescription)") } } }
    func setMode(_ mode: BufferMode, completion: @escaping (Result<Void, Error>) -> Void) {
        writer.async { [weak self] in
            do {
                guard let self, let store = self.store else { throw ReplayError.message("No audio buffer is available") }
                if self.active.load(ordering: .acquiring) {
                    self.drain()
                    guard !self.reportedFailure.load(ordering: .acquiring) else { throw ReplayError.message("Capture is stopping; retry switching shortly") }
                }
                try store.setMode(mode)
                self.bufferedSeconds.store(store.availableSeconds, ordering: .relaxed)
                completion(.success(()))
            } catch {
                if let self, self.active.load(ordering: .acquiring) { self.report("Could not change buffer mode: \(error.localizedDescription)") }
                completion(.failure(error))
            }
        }
    }
    func saveLast(minutes: Int, to url: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        saveLast(seconds: minutes * 60, to: url, completion: completion)
    }
    private func exportEnd(_ store: HybridBuffer, frame: Int64) -> UInt64? {
        guard let start = alignmentStartNanoseconds, outputRate > 0 else { return previousEndNanoseconds }
        let current = start + UInt64((Double(segmentFrames) / outputRate * 1e9).rounded())
        let delay = UInt64((Double(max(0, store.totalFrames - frame)) / store.sampleRate * 1e9).rounded())
        return current >= delay ? current - delay : nil
    }

    let sessionID = UUID()
    struct History {
        let session: UUID
        let end: Double
        let available: Double
        let gaps: [Range<Double>]
    }

    func readHistory(_ completion: @escaping (History) -> Void) {
        writer.async {
            guard let store = self.store,
                  let host = self.exportEnd(store, frame: store.exportableEnd) else { return }
            let end = Double(host) / 1e9
            let origin = end - Double(store.exportableEnd) / store.sampleRate
            let gaps = store.interruptions.map { gap in
                (origin + Double(gap.lowerBound) / store.sampleRate)..<(origin + Double(gap.upperBound) / store.sampleRate)
            }
            completion(History(session: self.sessionID, end: end, available: Double(store.availableFrames) / store.sampleRate, gaps: gaps))
        }
    }

    func saveLast(seconds: Int, to url: URL, progress: @escaping (Double) -> Void = { _ in }, snapshotReady: ((UInt64?, TimeInterval) -> Void)? = nil, completion: @escaping (Result<Void, Error>) -> Void) {
        writer.async { [weak self] in
            do {
                guard let self, let store = self.store else { throw ReplayError.message("No buffered audio is available") }
                if self.active.load(ordering: .acquiring) {
                    self.drain()
                    guard !self.reportedFailure.load(ordering: .acquiring) else { throw ReplayError.message("Capture is stopping; retry saving shortly") }
                }
                let snapshot = try store.snapshot(seconds: seconds)
                let end = exportEnd(store, frame: snapshot.end)
                snapshotReady?(end, Double(snapshot.validFrames) / store.sampleRate)
                DispatchQueue.global(qos: .userInitiated).async { do { try HybridBuffer.export(snapshot: snapshot, to: url, progress: progress); completion(.success(())) } catch { completion(.failure(error)) } }
            } catch { completion(.failure(error)) }
        }
    }
    func healthIssue() -> String? {
        let now = DispatchTime.now().uptimeNanoseconds
        let timeout: UInt64 = 4_000_000_000
        if let synchronizedInput {
            if let issue = synchronizedInput.issue { fallbackToIndependent.store(true, ordering: .releasing); return issue }
            let last = max(startTime, synchronizedInput.lastActivityNanoseconds)
            if now > last && now - last >= timeout {
                fallbackToIndependent.store(true, ordering: .releasing)
                return "Synchronized audio stopped delivering frames."
            }
        } else {
            let lastSystem = lastSystemFrame.load(ordering: .relaxed)
            let lastMic = lastMicFrame.load(ordering: .relaxed)
            if now > lastSystem && now - lastSystem >= timeout { return "System audio stopped delivering frames." }
            if now > lastMic && now - lastMic >= timeout { return "Microphone stopped delivering frames." }
        }
        if let input = try? defaultDevice(kAudioHardwarePropertyDefaultInputDevice), input != inputDevice { return "Audio device changed." }
        if let output = try? defaultDevice(kAudioHardwarePropertyDefaultOutputDevice), output != outputDevice { return "Audio device changed." }
        return nil
    }
    @discardableResult func stop(preserveBuffer: Bool = false) -> String? {
        active.store(false, ordering: .releasing)
        usingSynchronized.store(false, ordering: .releasing)
        removeDeviceListeners()
        if let micConfigurationObserver { NotificationCenter.default.removeObserver(micConfigurationObserver); self.micConfigurationObserver = nil }
        if let ioProc { AudioDeviceStop(aggregate, ioProc); AudioDeviceDestroyIOProcID(aggregate, ioProc); self.ioProc = nil }
        if micInstalled { microphone.inputNode.removeTap(onBus: 0); micInstalled = false }
        microphone.stop()
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
        return writer.sync {
            drainTimer?.cancel(); drainTimer = nil
            // Stop and free the native callback only after any in-flight writer
            // drain has finished using its ring buffer.
            synchronizedInput?.stop()
            synchronizedInput = nil; synchronizedPCM = nil; synchronizedOutput = nil; synchronizedConverter = nil
            var cleanupError: String?
            if !preserveBuffer {
                if let store { do { try store.remove() } catch { cleanupError = "Could not clear buffered audio: \(error.localizedDescription)" } }
                store = nil
            }
            return cleanupError
        }
    }
    /// Transfer the stopped encoder and its timeline to a replacement engine.
    /// The caller must first stop this engine with preserveBuffer enabled.
    func detachResumeState() -> ResumeState? {
        writer.sync {
            guard !active.load(ordering: .acquiring), let store else { return nil }
            let end: UInt64?
            if let start = alignmentStartNanoseconds, outputRate > 0 {
                end = start + UInt64((Double(segmentFrames) / outputRate * 1_000_000_000).rounded())
            } else {
                end = previousEndNanoseconds
            }
            self.store = nil
            return ResumeState(store: store, endHostNanoseconds: end, preferIndependent: fallbackToIndependent.load(ordering: .acquiring))
        }
    }

    func restoreResumeState(_ state: ResumeState) {
        writer.sync { precondition(store == nil); store = state.store; previousEndNanoseconds = state.endHostNanoseconds }
    }

    #if REPLAY_TESTING
    /// Feeds deterministic samples into the same drain and compression path as capture.
    func configureTest(outputRate: Double, micRate: Double, systemStartNanos: UInt64, micStartNanos: UInt64, systemRate: Double? = nil, resuming: ResumeState? = nil) throws {
        self.outputRate = outputRate
        guard outputRate == 48_000 else { throw ReplayError.message("Unsupported test sample rate") }
        store = try resuming?.store ?? HybridBuffer(mode: initialMode, minutes: minutes)
        previousEndNanoseconds = resuming?.endHostNanoseconds
        _ = systemRing; _ = systemRightRing; _ = micRing; _ = convertedMic
        try prepareSystemBuffers(sampleRate: systemRate ?? outputRate, targetRate: outputRate)
        try prepareMicBuffers(sampleRate: micRate, channels: 1, interleaved: false, targetRate: outputRate)
        firstSystemHost.store(AudioConvertNanosToHostTime(systemStartNanos), ordering: .releasing)
        firstMicHost.store(AudioConvertNanosToHostTime(micStartNanos), ordering: .releasing)
        active.store(true, ordering: .releasing)
    }
    func injectTest(system: [Float], systemRight: [Float]? = nil, microphone: [Float]) {
        let right = systemRight ?? system
        if !system.withUnsafeBufferPointer({ systemRing.push($0.baseAddress!, count: $0.count) }) { systemOverflow.store(true, ordering: .releasing) }
        if !right.withUnsafeBufferPointer({ systemRightRing.push($0.baseAddress!, count: $0.count) }) { systemOverflow.store(true, ordering: .releasing) }
        if !microphone.withUnsafeBufferPointer({ micRing.push($0.baseAddress!, count: $0.count) }) { micOverflow.store(true, ordering: .releasing) }
        drain()
    }
    func snapshotTest() throws -> HybridBuffer.Snapshot {
        drain()
        guard !reportedFailure.load(ordering: .acquiring), let store else { throw ReplayError.message("Test capture failed") }
        return try store.snapshot(minutes: minutes)
    }
    func stopTest() { active.store(false, ordering: .releasing); try? store?.remove(); store = nil }
    func injectFailureTest() { report("Simulated capture interruption") }
    func injectDeviceChangeTest() -> Bool {
        guard let listener = deviceListeners.first(where: { $0.1.mSelector == kAudioDevicePropertyNominalSampleRate }) else { return false }
        var address = listener.1
        withUnsafePointer(to: &address) { listener.2(1, $0) }
        return true
    }
    var deviceListenerCountTest: Int { deviceListeners.count }
    #endif

    private func report(_ text: String) {
        let result = reportedFailure.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing)
        if result.exchanged { failed(text) }
    }
    private func check(_ status: OSStatus, _ operation: String) throws { if status != noErr { throw ReplayError.message("\(operation) failed (\(status))") } }
    private func defaultDevice(_ selector: AudioObjectPropertySelector) throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device: AudioObjectID = 0; var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device), "Read default audio device")
        return device
    }
}
