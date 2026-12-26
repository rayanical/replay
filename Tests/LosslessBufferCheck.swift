import Foundation
import FLACCore

@main struct LosslessBufferCheck {
    static func main() throws {
        let buffer = LosslessBuffer(mode: .flac, minutes: 1)
        for second in 0..<72 {
            if second == 17 { try buffer.setMode(.pcm) }
            if second == 38 { try buffer.setMode(.flac) }
            let left = [Float](repeating: Float(second + 1) / 128, count: 48_000)
            let right = [Float](repeating: -Float(second + 1) / 128, count: 48_000)
            let mic = [Float](repeating: Float(second + 1) / 256, count: 48_000)
            try left.withUnsafeBufferPointer { l in try right.withUnsafeBufferPointer { r in try mic.withUnsafeBufferPointer { m in
                try buffer.append(left: l.baseAddress!, right: r.baseAddress!, mic: m.baseAddress!, count: l.count)
            } } }
        }
        precondition(buffer.availableSeconds == 60)
        let snapshot = try buffer.snapshot(minutes: 1)
        precondition(snapshot.start == 12 * 48_000 && snapshot.validFrames == 60 * 48_000)
        try buffer.appendSilence(frames: 48_000)
        var checked = 0
        for block in snapshot.blocks {
            let samples: [Int16]
            if block.mode == .flac {
                var output: UnsafeMutablePointer<Int16>?, count: UInt32 = 0
                let status = block.bytes.withUnsafeBytes { raw in TFFLACDecode(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, UInt32(block.frames), &output, &count) }
                precondition(status == 0 && Int(count) == block.frames && output != nil)
                samples = Array(UnsafeBufferPointer(start: output!, count: block.frames * 3))
                TFFLACFree(output)
            } else {
                samples = block.bytes.withUnsafeBytes { raw in
                    (0..<(raw.count / 2)).map { raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self) }
                }
            }
            let start = max(snapshot.start, block.start), end = min(snapshot.end, block.end)
            guard start < end else { continue }
            for frame in stride(from: start, to: end, by: 4799) {
                let second = Int(frame / 48_000)
                let offset = Int(frame - block.start) * 3
                precondition(samples[offset] == Int16((second + 1) * 256))
                precondition(samples[offset + 1] == Int16(-(second + 1) * 256))
                precondition(samples[offset + 2] == Int16((second + 1) * 128))
                checked += 1
            }
        }
        precondition(checked > 500)
        buffer.setRetention(minutes: 1)
        precondition(buffer.availableSeconds == 60)
        print("Lossless buffer: rollover, immutable snapshot, 3 channels, FLAC/PCM transitions, and live tail passed (\(checked) samples)")
    }
}
