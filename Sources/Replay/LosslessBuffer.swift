import Foundation
import FLACCore

/// A writer-confined rolling buffer. Sealed blocks are immutable, allowing a
/// snapshot to outlive eviction and be exported without blocking capture.
final class LosslessBuffer {
    enum Mode: String { case flac, pcm }
    struct Block {
        let start: Int64
        let frames: Int
        let mode: Mode
        let bytes: Data
        var end: Int64 { start + Int64(frames) }
    }
    struct Snapshot {
        let blocks: [Block]
        let start: Int64
        let end: Int64
        var validFrames: Int64 { end - start }
    }

    private let blockFrames = 240_000 // Five seconds at the shared 48 kHz rate.
    private var mode: Mode
    private var retainedFrames: Int64
    private var blocks: [Block] = []
    private var pending: [Int16]
    private var pendingFrames = 0
    private(set) var totalFrames: Int64 = 0

    init(mode: Mode, minutes: Int) {
        self.mode = mode
        retainedFrames = Int64(max(1, min(60, minutes))) * 60 * 48_000
        pending = Array(repeating: 0, count: 240_000 * 3)
    }

    var oldestRetainedFrame: Int64 {
        let firstStored = blocks.first?.start ?? (totalFrames - Int64(pendingFrames))
        return max(firstStored, max(0, totalFrames - retainedFrames))
    }
    var availableSeconds: Int { Int((totalFrames - oldestRetainedFrame) / 48_000) }
    func setRetention(minutes: Int) {
        retainedFrames = Int64(max(1, min(60, minutes))) * 60 * 48_000
        evict()
    }
    func setMode(_ newMode: Mode) throws {
        guard newMode != mode else { return }
        try sealPending()
        mode = newMode
    }

    func append(left: UnsafePointer<Float>, right: UnsafePointer<Float>, mic: UnsafePointer<Float>, count: Int) throws {
        guard count >= 0 else { throw ReplayError.message("Invalid audio length") }
        var offset = 0
        while offset < count {
            let size = min(count - offset, blockFrames - pendingFrames)
            pending.withUnsafeMutableBufferPointer { destination in
                ReplayPCMInterleave(left.advanced(by: offset), right.advanced(by: offset), mic.advanced(by: offset), destination.baseAddress!.advanced(by: pendingFrames * 3), UInt32(size))
            }
            pendingFrames += size; totalFrames += Int64(size); offset += size
            if pendingFrames == blockFrames { try sealPending() }
            evict()
        }
    }

    func appendSilence(frames: Int) throws {
        guard frames >= 0 else { throw ReplayError.message("Invalid silence length") }
        let zeros = [Float](repeating: 0, count: min(max(1, frames), 8192))
        try zeros.withUnsafeBufferPointer { samples in
            var remaining = frames
            while remaining > 0 {
                let count = min(remaining, samples.count)
                try append(left: samples.baseAddress!, right: samples.baseAddress!, mic: samples.baseAddress!, count: count)
                remaining -= count
            }
        }
    }

    private func sealPending() throws {
        guard pendingFrames > 0 else { return }
        let start = totalFrames - Int64(pendingFrames)
        let pcmSize = pendingFrames * 3 * MemoryLayout<Int16>.size
        var compressed: Data?
        if mode == .flac {
            var output: UnsafeMutablePointer<UInt8>?
            var length = 0
            let result = pending.withUnsafeBufferPointer { ReplayFLACEncode($0.baseAddress, UInt32(pendingFrames), &output, &length) }
            guard result == 0, let output, length > 0 else { throw ReplayError.message("Could not compress audio history") }
            compressed = Data(bytesNoCopy: output, count: length, deallocator: .custom { pointer, _ in ReplayFLACFree(pointer) })
        }
        if let compressed, compressed.count < pcmSize {
            blocks.append(Block(start: start, frames: pendingFrames, mode: .flac, bytes: compressed))
        } else {
            let pcm = pending.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: pcmSize) }
            blocks.append(Block(start: start, frames: pendingFrames, mode: .pcm, bytes: pcm))
        }
        pendingFrames = 0
    }

    private func evict() {
        let oldest = max(0, totalFrames - retainedFrames)
        while let block = blocks.first, block.end <= oldest { blocks.removeFirst() }
    }

    /// Include the partial live edge as PCM, without modifying writer state.
    func snapshot(minutes: Int) throws -> Snapshot {
        let requested = Int64(max(1, min(60, minutes))) * 60 * 48_000
        let start = max(oldestRetainedFrame, totalFrames - requested)
        guard totalFrames > start else { throw ReplayError.message("No audio has been buffered yet") }
        var result = blocks.filter { $0.end > start }
        if pendingFrames > 0 {
            let bytes = pending.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: pendingFrames * 3 * MemoryLayout<Int16>.size) }
            result.append(Block(start: totalFrames - Int64(pendingFrames), frames: pendingFrames, mode: .pcm, bytes: bytes))
        }
        return Snapshot(blocks: result, start: start, end: totalFrames)
    }
}
