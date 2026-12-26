import Foundation
import AVFoundation

@main struct LongRetentionCheck {
    static func main() throws {
        let store = try SegmentStore(sampleRate: 48_000, minutes: 60)
        let system = (0..<48000).map { Float(sin(2.0 * Double.pi * 440.0 * Double($0) / 48000.0) * 0.2) }
        let mic = (0..<48000).map { Float(sin(2.0 * Double.pi * 700.0 * Double($0) / 48000.0) * 0.2) }
        for _ in 0..<3660 { try store.append(system: system, microphone: mic) }
        let snapshotStart = DispatchTime.now().uptimeNanoseconds
        let snapshot = try store.snapshot(minutes: 60)
        let snapshotMS = Double(DispatchTime.now().uptimeNanoseconds - snapshotStart) / 1_000_000
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-long-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url); try? store.remove() }
        let exportStart = DispatchTime.now().uptimeNanoseconds
        try SegmentStore.export(snapshot: snapshot, to: url)
        let exportMS = Double(DispatchTime.now().uptimeNanoseconds - exportStart) / 1_000_000
        let file = try AVAudioFile(forReading: url)
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! NSNumber
        print("61 simulated minutes; retained frames: \(file.length), clip bytes: \(size), snapshot ms: \(snapshotMS), export ms: \(exportMS)")
        precondition(file.length == 3600 * 48000)
        precondition(size.intValue < 105_000_000)
    }
}
