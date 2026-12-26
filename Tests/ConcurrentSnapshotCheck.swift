import Foundation
import AVFoundation

private final class Results {
    private let lock = NSLock()
    private var failures: [String] = []
    func record(_ message: String) { lock.lock(); failures.append(message); lock.unlock() }
    func verify() { lock.lock(); defer { lock.unlock() }; precondition(failures.isEmpty, failures.joined(separator: "; ")) }
}
@main struct ConcurrentSnapshotCheck {
    static func main() throws {
        let store = try SegmentStore(sampleRate: 48_000, minutes: 1)
        defer { try? store.remove() }
        let samples = (0..<48_000).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48_000) * 0.2) }
        let group = DispatchGroup(), results = Results()
        for second in 0..<80 {
            try store.append(system: samples, microphone: samples)
            guard second % 10 == 9 else { continue }
            let snapshot = try store.snapshot(minutes: 1)
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-snapshot-\(UUID()).m4a")
                defer { try? FileManager.default.removeItem(at: url) }
                do {
                    try SegmentStore.export(snapshot: snapshot, to: url)
                    let file = try AVAudioFile(forReading: url)
                    if file.length != snapshot.validFrames { results.record("Incorrect snapshot length") }
                } catch { results.record(error.localizedDescription) }
            }
        }
        guard group.wait(timeout: .now() + 30) == .success else { throw ReplayError.message("Concurrent snapshot export timed out") }
        results.verify()
        print("Eight immutable snapshots exported correctly while capture continued and retention rolled over")
    }
}
