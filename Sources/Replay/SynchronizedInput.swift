import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import RealtimeCore

/// A private aggregate device which lets Core Audio align a microphone and a
/// process tap on one clock. All conversion and encoding remain off the IOProc.
final class SynchronizedInput {
    private var tap: AudioObjectID = 0
    private var device: AudioDeviceID = 0
    private var ioProc: AudioDeviceIOProcID?
    private var micBufferCount = 0
    private var tapBufferCount = 0
    private(set) var sampleRate: Double = 0
    private var capture: OpaquePointer?
    private var started = false

    init(inputDevice: AudioObjectID) throws {
        do {
            let inputUID = try Self.deviceUID(inputDevice)
            let microphoneChannels = try Self.bufferChannels(inputDevice)
            guard !microphoneChannels.isEmpty, microphoneChannels[0] > 0 else { throw ReplayError.message("Microphone has no input channels") }
            micBufferCount = microphoneChannels.count
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            description.name = "Timefold system audio"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            try Self.check(AudioHardwareCreateProcessTap(description, &tap), "Create system audio tap")
            let options: [String: Any] = [
                kAudioAggregateDeviceNameKey as String: "Timefold Capture",
                kAudioAggregateDeviceUIDKey as String: "local.timefold.capture.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey as String: true,
                kAudioAggregateDeviceIsStackedKey as String: false,
                kAudioAggregateDeviceMainSubDeviceKey as String: inputUID,
                kAudioAggregateDeviceSubDeviceListKey as String: [[kAudioSubDeviceUIDKey as String: inputUID]],
                kAudioAggregateDeviceTapListKey as String: [[kAudioSubTapUIDKey as String: description.uuid.uuidString, kAudioSubTapDriftCompensationKey as String: true]]
            ]
            try Self.check(AudioHardwareCreateAggregateDevice(options as CFDictionary, &device), "Create synchronized audio device")
            let aggregateChannels = try Self.bufferChannels(device)
            guard aggregateChannels.count > micBufferCount,
                  Array(aggregateChannels.prefix(micBufferCount)) == microphoneChannels else {
                throw ReplayError.message("Unsupported synchronized microphone layout")
            }
            let tapChannels = Array(aggregateChannels.dropFirst(micBufferCount))
            guard tapChannels == [2] || tapChannels == [1, 1] else { throw ReplayError.message("Unsupported synchronized system-audio layout") }
            tapBufferCount = tapChannels.count
            try Self.validateStreamFormats(device)
            var stream = AudioStreamBasicDescription()
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat, mScope: kAudioDevicePropertyScopeInput, mElement: 0)
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &stream), "Read synchronized audio format")
            guard stream.mSampleRate >= 8_000, stream.mSampleRate <= 192_000, stream.mBitsPerChannel == 32,
                  stream.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { throw ReplayError.message("Unsupported synchronized audio format") }
            sampleRate = stream.mSampleRate
            guard let context = TFRealtimeCaptureCreate(262_144, micBufferCount, tapBufferCount, sampleRate) else {
                throw ReplayError.message("Real-time audio buffer unavailable")
            }
            capture = context
            try Self.check(AudioDeviceCreateIOProcID(device, TFRealtimeCaptureIOProc, UnsafeMutableRawPointer(context), &ioProc), "Create synchronized audio callback")
        } catch {
            cleanup()
            throw error
        }
    }

    func start() throws {
        guard let capture else { throw ReplayError.message("Real-time audio buffer unavailable") }
        TFRealtimeCaptureSetActive(capture, 1)
        let status = AudioDeviceStart(device, ioProc)
        if status != noErr {
            TFRealtimeCaptureSetActive(capture, 0)
            throw ReplayError.message("Start synchronized audio capture failed (\(status))")
        }
        started = true
    }

    func stop() { cleanup() }
    deinit { cleanup() }

    private func cleanup() {
        if let capture { TFRealtimeCaptureSetActive(capture, 0) }
        if let ioProc {
            if started { AudioDeviceStop(device, ioProc) }
            AudioDeviceDestroyIOProcID(device, ioProc)
            self.ioProc = nil
        }
        started = false
        if let capture { TFRealtimeCaptureDestroy(capture); self.capture = nil }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device); device = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
    }

    var firstHostNanoseconds: UInt64 {
        guard let capture else { return 0 }
        let host = TFRealtimeCaptureFirstHost(capture)
        return host == 0 ? 0 : AudioConvertHostTimeToNanos(host)
    }
    var lastActivityNanoseconds: UInt64 {
        guard let capture else { return 0 }
        let host = TFRealtimeCaptureLastActivity(capture)
        return host == 0 ? 0 : AudioConvertHostTimeToNanos(host)
    }
    var queuedFrames: Int { guard let capture else { return 0 }; return TFRealtimeCaptureAvailableFrames(capture) }
    var issue: String? {
        guard let capture else { return "Synchronized audio is unavailable." }
        let errors = TFRealtimeCaptureErrors(capture)
        if errors & UInt32(TF_CAPTURE_OVERFLOW) != 0 { return "Synchronized capture could not keep up." }
        if errors & UInt32(TF_CAPTURE_LAYOUT) != 0 { return "Synchronized audio layout changed." }
        if errors & UInt32(TF_CAPTURE_TIMING) != 0 { return "Synchronized audio timing was interrupted." }
        return nil
    }

    /// Drains a matching number of mic, left and right frames into C/L/R PCM.
    func pull(into buffer: AVAudioPCMBuffer) -> Int {
        guard let capture, let channels = buffer.floatChannelData, buffer.format.channelCount == 3 else { return 0 }
        let count = TFRealtimeCaptureRead(capture, channels[0], channels[1], channels[2], Int(buffer.frameCapacity))
        buffer.frameLength = AVAudioFrameCount(count)
        return count
    }

    private static func validateStreamFormats(_ device: AudioObjectID) throws {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput, mElement: 0)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size), "Read audio stream list size")
        guard size > 0, Int(size) % MemoryLayout<AudioObjectID>.size == 0 else { throw ReplayError.message("Audio stream list unavailable") }
        var streams = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        try streams.withUnsafeMutableBytes { bytes in
            try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, bytes.baseAddress!), "Read audio stream list")
        }
        for stream in streams {
            var formatAddress = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
            var format = AudioStreamBasicDescription(), formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioObjectGetPropertyData(stream, &formatAddress, 0, nil, &formatSize, &format), "Read audio stream format")
            let interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
            let expectedBytes = UInt32(MemoryLayout<Float>.size) * (interleaved ? format.mChannelsPerFrame : 1)
            guard format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
                  format.mChannelsPerFrame > 0, format.mBytesPerFrame == expectedBytes,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mFormatFlags & kAudioFormatFlagIsPacked != 0,
                  format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else {
                throw ReplayError.message("Unsupported synchronized audio stream format")
            }
        }
    }

    private static func bufferChannels(_ device: AudioObjectID) throws -> [UInt32] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeInput, mElement: 0)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size), "Read audio buffer layout size")
        guard size >= MemoryLayout<AudioBufferList>.size else { throw ReplayError.message("Audio buffer layout unavailable") }
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { bytes.deallocate() }
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, bytes), "Read audio buffer layout")
        return UnsafeMutableAudioBufferListPointer(bytes.assumingMemoryBound(to: AudioBufferList.self)).map { $0.mNumberChannels }
    }

    private static func deviceUID(_ device: AudioObjectID) throws -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString>.size)
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value), "Read microphone identity")
        guard let value else { throw ReplayError.message("Microphone identity unavailable") }
        return value.takeRetainedValue() as String
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw ReplayError.message("\(operation) failed (\(status))") }
    }
}
