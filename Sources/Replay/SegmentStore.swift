import Foundation
import AVFoundation
import AudioToolbox

/// AAC packets are retained in memory. Access is confined to the writer queue;
/// snapshots retain immutable packet data while capture continues.
final class SegmentStore {
    struct Snapshot {
        let packets: [Data]
        let format: AudioStreamBasicDescription
        let cookie: Data
        let validFrames: Int64
        let primingFrames: Int32
    }

    private let pcmFormat: AVAudioFormat
    private let aacFormat: AVAudioFormat
    private let encoder: AVAudioConverter
    private let pcm: AVAudioPCMBuffer
    private let compressed: AVAudioCompressedBuffer
    private var packets: [Data?]
    private var head = 0
    private var count = 0
    private var firstSequence: Int64 = 0
    private var nextSequence: Int64 = 0
    private var retainedPackets: Int
    private let framesPerPacket: Int64 = 1024
    private let prerollPackets: Int64 = 2
    private(set) var totalFrames: Int64 = 0
    var sampleRate: Double { pcmFormat.sampleRate }

    // Used only to remove disk buffers from earlier Timefold versions.
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("AudioReplay-Rolling", isDirectory: true)
    static func clearAbandoned(root: URL = root) throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    init(sampleRate: Double, minutes: Int) throws {
        guard sampleRate > 0, sampleRate.isFinite,
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_3_0_B) else {
            throw ReplayError.message("Unsupported audio format")
        }
        // AAC 3.0 B uses C/L/R: microphone in the center, stereo system audio left/right.
        let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: layout)
        var description = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: AudioFormatFlags(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0, mFramesPerPacket: 1024,
            mBytesPerFrame: 0, mChannelsPerFrame: 3, mBitsPerChannel: 0, mReserved: 0)
        guard let aacFormat = AVAudioFormat(streamDescription: &description, channelLayout: layout),
              let encoder = AVAudioConverter(from: pcmFormat, to: aacFormat),
              let pcm = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 8192) else {
            throw ReplayError.message("Could not create AAC encoder")
        }
        encoder.bitRate = 192_000
        self.pcmFormat = pcmFormat
        self.aacFormat = aacFormat
        self.encoder = encoder
        self.pcm = pcm
        compressed = AVAudioCompressedBuffer(format: aacFormat, packetCapacity: 32, maximumPacketSize: encoder.maximumOutputPacketSize)
        // Bounded for at most one hour, plus decoder pre-roll and AAC framing.
        let maximum = Int(ceil(sampleRate * 3600 / 1024)) + 32
        packets = Array(repeating: nil, count: maximum)
        retainedPackets = min(maximum, Int(ceil(sampleRate * Double(max(1, min(60, minutes)) * 60) / 1024)) + 28)
    }

    func setRetention(minutes: Int) throws {
        retainedPackets = min(packets.count, Int(ceil(pcmFormat.sampleRate * Double(max(1, min(60, minutes)) * 60) / 1024)) + 28)
        evict()
    }

    func append(system: [Float], microphone: [Float]) throws {
        try append(systemLeft: system, systemRight: system, microphone: microphone)
    }

    func append(systemLeft: [Float], systemRight: [Float], microphone: [Float]) throws {
        guard systemLeft.count == systemRight.count, systemLeft.count == microphone.count else { throw ReplayError.message("Audio channel lengths differ") }
        try systemLeft.withUnsafeBufferPointer { left in
            try systemRight.withUnsafeBufferPointer { right in
                try microphone.withUnsafeBufferPointer { mic in
                    guard let l = left.baseAddress, let r = right.baseAddress, let m = mic.baseAddress else { return }
                    try append(systemLeft: l, systemRight: r, microphone: m, count: left.count)
                }
            }
        }
    }

    /// Copies directly from reusable capture buffers into the three-channel encoder.
    func append(systemLeft: UnsafePointer<Float>, systemRight: UnsafePointer<Float>, microphone: UnsafePointer<Float>, count: Int) throws {
        guard count >= 0 else { throw ReplayError.message("Invalid audio length") }
        var offset = 0
        while offset < count {
            let chunk = min(count - offset, Int(pcm.frameCapacity))
            guard let channels = pcm.floatChannelData else { throw ReplayError.message("Audio buffer unavailable") }
            pcm.frameLength = AVAudioFrameCount(chunk)
            channels[0].update(from: microphone.advanced(by: offset), count: chunk)
            channels[1].update(from: systemLeft.advanced(by: offset), count: chunk)
            channels[2].update(from: systemRight.advanced(by: offset), count: chunk)
            var supplied = false
            var error: NSError?
            let status = encoder.convert(to: compressed, error: &error) { _, inputStatus in
                if supplied { inputStatus.pointee = .noDataNow; return nil }
                supplied = true; inputStatus.pointee = .haveData; return self.pcm
            }
            if let error { throw error }
            guard status != .error, supplied else { throw ReplayError.message("AAC encoder did not accept audio") }
            guard let descriptions = compressed.packetDescriptions else { throw ReplayError.message("AAC packet descriptions unavailable") }
            for index in 0..<Int(compressed.packetCount) {
                let description = descriptions[index]
                let start = Int(description.mStartOffset), length = Int(description.mDataByteSize)
                guard start >= 0, length > 0, start + length <= Int(compressed.byteLength) else { throw ReplayError.message("Invalid AAC packet") }
                push(Data(bytes: compressed.data.advanced(by: start), count: length))
            }
            totalFrames += Int64(chunk)
            offset += chunk
        }
    }

    /// Advance the timeline across a known capture interruption without inventing audio.
    func appendSilence(frames: Int) throws {
        guard frames >= 0 else { throw ReplayError.message("Invalid silence length") }
        let zeros = [Float](repeating: 0, count: min(8192, max(1, frames)))
        try zeros.withUnsafeBufferPointer { buffer in
            var remaining = frames
            while remaining > 0 {
                let chunk = min(remaining, buffer.count)
                try append(systemLeft: buffer.baseAddress!, systemRight: buffer.baseAddress!, microphone: buffer.baseAddress!, count: chunk)
                remaining -= chunk
            }
        }
    }

    private func push(_ packet: Data) {
        if count == packets.count { packets[head] = nil; head = (head + 1) % packets.count; count -= 1; firstSequence += 1 }
        packets[(head + count) % packets.count] = packet
        count += 1; nextSequence += 1
        evict()
    }
    private func evict() {
        while count > retainedPackets { packets[head] = nil; head = (head + 1) % packets.count; count -= 1; firstSequence += 1 }
    }

    /// End position of fully encoded audio, excluding the encoder's priming frames.
    var encodedEndFrame: Int64 { max(0, nextSequence * framesPerPacket - Int64(encoder.primeInfo.leadingFrames)) }

    /// Available valid encoded audio, rounded down to whole seconds.
    var availableSeconds: Int {
        let prime = Int64(encoder.primeInfo.leadingFrames)
        let end = nextSequence * framesPerPacket - prime
        let earliest = firstSequence == 0 ? 0 : max(0, (firstSequence + prerollPackets) * framesPerPacket - prime)
        return max(0, Int(Double(max(0, end - earliest)) / pcmFormat.sampleRate))
    }

    /// Takes a bounded snapshot without touching the encoder or stopping capture.
    func snapshot(minutes: Int) throws -> Snapshot {
        try snapshot(seconds: max(1, min(60, minutes)) * 60, endingAt: encodedEndFrame)
    }

    func snapshot(seconds: Int) throws -> Snapshot {
        try snapshot(seconds: max(1, min(3600, seconds)), endingAt: encodedEndFrame)
    }

    /// Finish the current stream after a mode change, padding the codec so the
    /// final partially encoded audio is retained without adding silence.
    func finishedSnapshot(minutes: Int) throws -> Snapshot {
        let end = totalFrames
        try appendSilence(frames: 16384)
        return try snapshot(seconds: max(1, min(60, minutes)) * 60, endingAt: end)
    }

    private func snapshot(seconds: Int, endingAt end: Int64) throws -> Snapshot {
        guard let cookie = encoder.magicCookie, !cookie.isEmpty else { throw ReplayError.message("AAC encoder is not ready") }
        let encoderPrime = Int64(encoder.primeInfo.leadingFrames)
        guard end <= encodedEndFrame else { throw ReplayError.message("AAC encoder did not finish the clip (requested \(end), encoded \(encodedEndFrame))") }
        // Two preceding packets let the decoder warm up when clipping the middle of a stream.
        let earliest = firstSequence == 0 ? 0 : max(0, (firstSequence + prerollPackets) * framesPerPacket - encoderPrime)
        let requested = Int64(pcmFormat.sampleRate * Double(seconds))
        let start = max(earliest, end - requested)
        guard end > start else { throw ReplayError.message("No audio has been buffered yet") }
        let first = max(firstSequence, (start + encoderPrime) / framesPerPacket - prerollPackets)
        let trim = start + encoderPrime - first * framesPerPacket
        guard trim >= 0, trim <= Int64(Int32.max), first >= firstSequence else { throw ReplayError.message("Invalid audio clip boundaries") }
        let offset = Int(first - firstSequence)
        var snapshot: [Data] = []
        snapshot.reserveCapacity(count - offset)
        for i in offset..<count {
            guard let packet = packets[(head + i) % packets.count] else { throw ReplayError.message("A buffered packet is missing") }
            snapshot.append(packet)
        }
        guard !snapshot.isEmpty else { throw ReplayError.message("No encoded audio is available") }
        var format = aacFormat.streamDescription.pointee
        format.mFormatFlags = AudioFormatFlags(MPEG4ObjectID.AAC_LC.rawValue)
        return Snapshot(packets: snapshot, format: format, cookie: cookie, validFrames: end - start, primingFrames: Int32(trim))
    }


    /// Drop an expired prefix while retaining enough AAC packets for decoder warmup.
    static func dropping(_ frames: Int64, from snapshot: Snapshot) -> Snapshot {
        precondition(frames >= 0 && frames < snapshot.validFrames)
        let trim = Int64(snapshot.primingFrames) + frames
        let firstPacket = max(0, Int(trim / 1024) - 2)
        let priming = trim - Int64(firstPacket) * 1024
        return Snapshot(packets: Array(snapshot.packets.dropFirst(firstPacket)), format: snapshot.format, cookie: snapshot.cookie,
                        validFrames: snapshot.validFrames - frames, primingFrames: Int32(priming))
    }

    /// Decode a selected range from an immutable packet snapshot in memory.
    static func decode(snapshot: Snapshot, offset: Int64, frames: Int64,
                       consume: (UnsafePointer<Float>, UnsafePointer<Float>, UnsafePointer<Float>, Int) throws -> Void) throws {
        guard offset >= 0, frames >= 0, offset + frames <= snapshot.validFrames,
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_3_0_B) else { throw ReplayError.message("Invalid AAC clip range") }
        guard frames > 0 else { return }
        var description = snapshot.format
        guard let source = AVAudioFormat(streamDescription: &description, channelLayout: layout) else { throw ReplayError.message("Invalid AAC format") }
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: description.mSampleRate, interleaved: false, channelLayout: layout)
        guard let converter = AVAudioConverter(from: source, to: target), let pcm = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096),
              let maximum = snapshot.packets.map(\.count).max(), maximum > 0 else { throw ReplayError.message("Could not create AAC decoder") }
        converter.magicCookie = snapshot.cookie
        converter.primeMethod = .none
        let compressed = AVAudioCompressedBuffer(format: source, packetCapacity: 1, maximumPacketSize: maximum)
        var index = 0, skip = Int64(snapshot.primingFrames) + offset, remaining = frames
        while remaining > 0 {
            var error: NSError?
            let status = converter.convert(to: pcm, error: &error) { _, inputStatus in
                guard index < snapshot.packets.count else { inputStatus.pointee = .endOfStream; return nil }
                let packet = snapshot.packets[index]; index += 1
                packet.withUnsafeBytes { raw in if let base = raw.baseAddress { compressed.data.copyMemory(from: base, byteCount: packet.count) } }
                compressed.packetCount = 1; compressed.byteLength = UInt32(packet.count)
                compressed.packetDescriptions!.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
                inputStatus.pointee = .haveData
                return compressed
            }
            if let error { throw error }
            guard status != .error, let channels = pcm.floatChannelData else { throw ReplayError.message("AAC audio could not be decoded") }
            let count = Int64(pcm.frameLength), dropped = min(skip, count)
            skip -= dropped
            let emitted = min(remaining, count - dropped)
            if emitted > 0 {
                let start = Int(dropped)
                try consume(channels[1].advanced(by: start), channels[2].advanced(by: start), channels[0].advanced(by: start), Int(emitted))
                remaining -= emitted
            }
            if (status == .endOfStream || (pcm.frameLength == 0 && index == snapshot.packets.count)) && remaining > 0 { throw ReplayError.message("AAC clip ended early") }
        }
    }

    func remove() throws {
        // Release audio as soon as possible when capture stops.
        packets = []; count = 0
    }

    /// Muxes already-compressed AAC packets into an M4A file without re-encoding.
    static func export(snapshot: Snapshot, to url: URL, progress: (Double) -> Void = { _ in }) throws {
        var format = snapshot.format
        var file: AudioFileID?
        // Keep incomplete files private and off the final path until fully finalized.
        let staging = url.deletingLastPathComponent().appendingPathComponent(".timefold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("clip.m4a")
        func check(_ status: OSStatus, _ operation: String) throws {
            if status != noErr { throw ReplayError.message("\(operation) failed (\(status))") }
        }
        try check(AudioFileCreateWithURL(temporary as CFURL, kAudioFileM4AType, &format, .eraseFile, &file), "Create clip")
        guard let file else { throw ReplayError.message("Could not create clip") }
        var isOpen = true
        do {
            try snapshot.cookie.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { throw ReplayError.message("AAC format information unavailable") }
                try check(AudioFileSetProperty(file, kAudioFilePropertyMagicCookieData, UInt32(bytes.count), base), "Set audio format")
            }
            var packetIndex: Int64 = 0
            // Batch packet writes to reduce overhead for long clips.
            for start in stride(from: 0, to: snapshot.packets.count, by: 256) {
                let end = min(snapshot.packets.count, start + 256)
                var bytes = Data()
                bytes.reserveCapacity(snapshot.packets[start..<end].reduce(0) { $0 + $1.count })
                var descriptions: [AudioStreamPacketDescription] = []
                descriptions.reserveCapacity(end - start)
                for packet in snapshot.packets[start..<end] {
                    descriptions.append(AudioStreamPacketDescription(mStartOffset: Int64(bytes.count), mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count)))
                    bytes.append(packet)
                }
                var written = UInt32(end - start)
                try bytes.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { throw ReplayError.message("Empty audio packet batch") }
                    try descriptions.withUnsafeBufferPointer { table in
                        try check(AudioFileWritePackets(file, false, UInt32(raw.count), table.baseAddress, packetIndex, &written, base), "Write clip")
                    }
                }
                guard written == UInt32(end - start) else { throw ReplayError.message("Only part of the clip was written") }
                packetIndex += Int64(written)
                progress(Double(end) / Double(snapshot.packets.count))
            }
            let totalFrames = Int64(snapshot.packets.count) * 1024
            let remainder = totalFrames - Int64(snapshot.primingFrames) - snapshot.validFrames
            guard remainder >= 0, remainder <= Int64(Int32.max) else { throw ReplayError.message("Invalid AAC packet timing") }
            var packetTable = AudioFilePacketTableInfo(mNumberValidFrames: snapshot.validFrames, mPrimingFrames: snapshot.primingFrames, mRemainderFrames: Int32(remainder))
            try check(AudioFileSetProperty(file, kAudioFilePropertyPacketTableInfo, UInt32(MemoryLayout<AudioFilePacketTableInfo>.size), &packetTable), "Set clip timing")
            let status = AudioFileClose(file); isOpen = false
            try check(status, "Finish clip")
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            try FileManager.default.moveItem(at: temporary, to: url)
        } catch {
            if isOpen { AudioFileClose(file) }
            throw error
        }
    }
}

enum ReplayError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(message) = self { return message }; return nil }
}
