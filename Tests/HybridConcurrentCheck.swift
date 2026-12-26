import Foundation
import AVFoundation
private final class Failures {
    private let lock = NSLock(); private var messages: [String] = []
    func add(_ text: String) { lock.lock(); messages.append(text); lock.unlock() }
    func check() { lock.lock(); defer { lock.unlock() }; precondition(messages.isEmpty, messages.joined(separator: "; ")) }
}
@main struct HybridConcurrentCheck {
 static func main() throws {
    let store = try HybridBuffer(mode: .flac, minutes: 1), group = DispatchGroup(), failures = Failures()
    let samples = (0..<48_000).map { Float(sin(Double($0) * 2 * .pi * 440 / 48_000) * 0.2) }
    for second in 0..<24 {
        if second == 6 { try store.setMode(.aac) }
        if second == 12 { try store.setMode(.pcm) }
        if second == 18 { try store.setMode(.flac) }
        try samples.withUnsafeBufferPointer { b in try store.append(systemLeft:b.baseAddress!,systemRight:b.baseAddress!,microphone:b.baseAddress!,count:b.count) }
        if second % 6 != 5 { continue }
        let snapshot = try store.snapshot(minutes: 1)
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-hybrid-concurrent-\(UUID()).m4a")
            defer { try? FileManager.default.removeItem(at: url) }
            do { try HybridBuffer.export(snapshot:snapshot,to:url); let file=try AVAudioFile(forReading:url); if file.length != snapshot.validFrames { failures.add("Snapshot duration mismatch") } }
            catch { failures.add(error.localizedDescription) }
        }
    }
    try store.remove()
    guard group.wait(timeout: .now() + 30) == .success else { throw ReplayError.message("Concurrent exports timed out") }
    failures.check()
    print("Mixed-mode immutable snapshots exported while capture, switching, and removal continued")
 }
}
