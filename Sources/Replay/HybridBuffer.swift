import Foundation
import FLACCore

enum BufferMode: String, CaseIterable {
    case aac, flac, pcm
    static let defaultMode: BufferMode = .aac
    var label: String { switch self { case .flac: return "FLAC — lossless"; case .pcm: return "PCM — lowest CPU"; case .aac: return "AAC — default" } }
}

/// Writer-confined epochs preserve history across mode changes. Snapshots only
/// retain immutable data, so exports may proceed on a different queue.
final class HybridBuffer {
    enum Content { case aac(SegmentStore.Snapshot), lossless(LosslessBuffer.Snapshot) }
    struct Epoch { let start: Int64; let end: Int64; let content: Content }
    struct Snapshot { let epochs: [Epoch]; let start: Int64; let end: Int64; var validFrames: Int64 { end - start } }
    private enum Active { case aac(SegmentStore), lossless(LosslessBuffer) }
    var sampleRate: Double { 48_000 }
    private var active: Active
    private var mode: BufferMode
    private var retention: Int
    private var sealed: [Epoch] = []
    private var activeStart: Int64 = 0
    private(set) var totalFrames: Int64 = 0

    init(mode: BufferMode, minutes: Int) throws {
        self.mode = mode; retention = max(1, min(60, minutes))
        active = try Self.makeActive(mode: mode, minutes: retention)
    }
    private static func makeActive(mode: BufferMode, minutes: Int) throws -> Active {
        switch mode {
        case .aac: return .aac(try SegmentStore(sampleRate: 48_000, minutes: minutes))
        case .flac: return .lossless(LosslessBuffer(mode: .flac, minutes: minutes))
        case .pcm: return .lossless(LosslessBuffer(mode: .pcm, minutes: minutes))
        }
    }
    private(set) var interruptions: [Range<Int64>] = []
    var exportableEnd: Int64 {
        switch active {
        case .aac(let store): return activeStart + store.encodedEndFrame
        case .lossless(let store): return activeStart + store.totalFrames
        }
    }
    var availableFrames: Int64 {
        let earliestActive: Int64
        switch active {
        case .aac(let store): earliestActive = activeStart + store.exportableStart
        case .lossless(let store): earliestActive = activeStart + store.oldestRetainedFrame
        }
        let end = exportableEnd
        let earliest = max(end - Int64(retention) * 60 * 48_000, sealed.first?.start ?? earliestActive)
        return max(0, end - earliest)
    }
    var availableSeconds: Int { Int(availableFrames / 48_000) }
    func setRetention(minutes: Int) throws {
        retention = max(1, min(60, minutes))
        switch active { case .aac(let s): try s.setRetention(minutes: retention); case .lossless(let s): s.setRetention(minutes: retention) }
        evict()
    }
    func setMode(_ newMode: BufferMode) throws {
        guard newMode != mode else { return }
        let replacement = try Self.makeActive(mode: newMode, minutes: retention)
        if totalFrames > activeStart {
            switch active {
            case .aac(let store):
                let end = activeStart + store.totalFrames
                let snapshot = try store.finishedSnapshot(minutes: retention)
                sealed.append(Epoch(start: end - snapshot.validFrames, end: end, content: .aac(snapshot)))
            case .lossless(let store):
                let snapshot = try store.snapshot(minutes: retention)
                sealed.append(Epoch(start: activeStart + snapshot.start, end: activeStart + snapshot.end, content: .lossless(snapshot)))
            }
        }
        active = replacement; activeStart = totalFrames; mode = newMode; evict()
    }
    func append(systemLeft: UnsafePointer<Float>, systemRight: UnsafePointer<Float>, microphone: UnsafePointer<Float>, count: Int) throws {
        switch active {
        case .aac(let store): try store.append(systemLeft: systemLeft, systemRight: systemRight, microphone: microphone, count: count)
        case .lossless(let store): try store.append(left: systemLeft, right: systemRight, mic: microphone, count: count)
        }
        totalFrames += Int64(count); evict()
    }
    func appendSilence(frames: Int) throws {
        switch active { case .aac(let s): try s.appendSilence(frames: frames); case .lossless(let s): try s.appendSilence(frames: frames) }
        if frames > 0 { interruptions.append(totalFrames..<(totalFrames + Int64(frames))) }
        totalFrames += Int64(frames); evict()
    }
    private func evict() {
        let oldest = max(0, totalFrames - Int64(retention) * 60 * 48_000)
        while let first = interruptions.first, first.upperBound <= oldest { interruptions.removeFirst() }
        while let first = sealed.first, first.end <= oldest { sealed.removeFirst() }
        // Release expired data inside a partially retained epoch, too. Trimming
        // at five-second intervals avoids copying AAC packet indexes every drain.
        if let first = sealed.first, oldest - first.start >= 240_000 {
            let newStart = first.start + ((oldest - first.start) / 240_000) * 240_000
            let drop = newStart - first.start
            switch first.content {
            case .aac(let snapshot):
                sealed[0] = Epoch(start: newStart, end: first.end, content: .aac(SegmentStore.dropping(drop, from: snapshot)))
            case .lossless(let snapshot):
                let newLocalStart = snapshot.start + drop
                let trimmed = LosslessBuffer.Snapshot(blocks: snapshot.blocks.filter { $0.end > newLocalStart }, start: newLocalStart, end: snapshot.end)
                sealed[0] = Epoch(start: newStart, end: first.end, content: .lossless(trimmed))
            }
        }
    }
    func snapshot(minutes: Int) throws -> Snapshot {
        try snapshot(seconds: max(1, min(60, minutes)) * 60)
    }
    func snapshot(seconds: Int) throws -> Snapshot {
        var all = sealed
        switch active {
        case .aac(let store):
            if store.encodedEndFrame > 0 {
                let snap = try store.snapshot(minutes: retention)
                let end = activeStart + store.encodedEndFrame
                all.append(Epoch(start: end - snap.validFrames, end: end, content: .aac(snap)))
            }
        case .lossless(let store):
            if store.totalFrames > 0 {
                let snap = try store.snapshot(minutes: retention)
                all.append(Epoch(start: activeStart + snap.start, end: activeStart + snap.end, content: .lossless(snap)))
            }
        }
        guard let last = all.last else { throw ReplayError.message("No audio has been buffered yet") }
        let end = last.end, duration = Int64(max(1, min(retention * 60, seconds))) * 48_000
        let start = max(all.first!.start, max(0, end - duration))
        all.removeAll { $0.end <= start }
        guard end > start else { throw ReplayError.message("No audio has been buffered yet") }
        return Snapshot(epochs: all, start: start, end: end)
    }
    func remove() throws {
        sealed.removeAll()
        if case .aac(let store) = active { try store.remove() }
        // Release lossless blocks immediately as well.
        active = try Self.makeActive(mode: mode, minutes: retention)
        activeStart = 0; totalFrames = 0
    }

    static func export(snapshot: Snapshot, to url: URL, progress: @escaping (Double) -> Void = { _ in }) throws {
        var lastUpdate = DispatchTime.now().uptimeNanoseconds
        progress(0)
        func update(_ value: Double, force: Bool = false) {
            let now = DispatchTime.now().uptimeNanoseconds
            if force || now - lastUpdate >= 100_000_000 {
                lastUpdate = now
                progress(min(1, max(0, value)))
            }
        }
        if snapshot.epochs.count == 1, let epoch = snapshot.epochs.first,
           case .aac(let aac) = epoch.content, snapshot.end == epoch.end {
            let drop = snapshot.start - epoch.start
            let selected = drop > 0 ? SegmentStore.dropping(drop, from: aac) : aac
            try SegmentStore.export(snapshot: selected, to: url) { update($0 * 0.99) }; update(1, force: true); return
        }
        let output = try SegmentStore(sampleRate: 48_000, minutes: 60)
        var position = snapshot.start
        for epoch in snapshot.epochs {
            let start = max(position, epoch.start), end = min(snapshot.end, epoch.end)
            guard end > start else { continue }
            guard start == position else { throw ReplayError.message("Audio history contains a gap") }
            var processed = position - snapshot.start
            let consume: (UnsafePointer<Float>, UnsafePointer<Float>, UnsafePointer<Float>, Int) throws -> Void = { left, right, mic, count in
                try output.append(systemLeft: left, systemRight: right, microphone: mic, count: count)
                processed += Int64(count)
                update(0.9 * Double(processed) / Double(snapshot.validFrames))
            }
            switch epoch.content {
            case .aac(let aac):
                try SegmentStore.decode(snapshot: aac, offset: start - epoch.start, frames: end - start, consume: consume)
            case .lossless(let lossless):
                try decode(lossless, start: lossless.start + start - epoch.start, end: lossless.start + end - epoch.start, consume: consume)
            }
            position = end
        }
        guard position == snapshot.end else { throw ReplayError.message("Audio history ended early") }
        let final = try output.finishedSnapshot(minutes: 60)
        guard final.validFrames == snapshot.validFrames else { throw ReplayError.message("Saved clip has an incorrect duration") }
        try SegmentStore.export(snapshot: final, to: url) { update(0.9 + $0 * 0.09) }
        update(1, force: true)
    }
    private static func decode(_ snapshot: LosslessBuffer.Snapshot, start: Int64, end: Int64,
                               consume: (UnsafePointer<Float>, UnsafePointer<Float>, UnsafePointer<Float>, Int) throws -> Void) throws {
        var position = start
        var left = [Float](repeating: 0, count: 8192), right = left, mic = left
        for block in snapshot.blocks {
            let begin = max(position, block.start), finish = min(end, block.end)
            guard finish > begin else { continue }
            guard begin == position else { throw ReplayError.message("Audio block is missing") }
            var decoded: UnsafeMutablePointer<Int16>?, frames: UInt32 = 0
            defer { if let decoded { ReplayFLACFree(decoded) } }
            if block.mode == .flac {
                let status = block.bytes.withUnsafeBytes { raw in ReplayFLACDecode(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, UInt32(block.frames), &decoded, &frames) }
                guard status == 0, Int(frames) == block.frames, decoded != nil else { throw ReplayError.message("Could not decode audio history") }
            }
            try block.bytes.withUnsafeBytes { raw in
                let base = block.mode == .flac ? UnsafeRawPointer(decoded!) : raw.baseAddress!
                var offset = Int(begin - block.start), remaining = Int(finish - begin)
                while remaining > 0 {
                    let count = min(8192, remaining)
                    left.withUnsafeMutableBufferPointer { l in right.withUnsafeMutableBufferPointer { r in mic.withUnsafeMutableBufferPointer { m in
                        ReplayPCMDeinterleave(base.advanced(by: offset * 6), l.baseAddress, r.baseAddress, m.baseAddress, UInt32(count))
                    } } }
                    try left.withUnsafeBufferPointer { l in try right.withUnsafeBufferPointer { r in try mic.withUnsafeBufferPointer { m in
                        try consume(l.baseAddress!, r.baseAddress!, m.baseAddress!, count)
                    } } }
                    offset += count; remaining -= count
                }
            }
            position = finish
        }
        guard position == end else { throw ReplayError.message("Audio block ended early") }
    }
}
