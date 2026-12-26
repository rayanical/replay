import Foundation
import AVFoundation
@main struct QuickSaveCheck {
 static func main() throws {
    let samples = [Float](repeating: 0.12, count: 48_000)
    for mode in [BufferMode.flac, .pcm, .aac] {
        let store = try HybridBuffer(mode: mode, minutes: 2)
        for _ in 0..<45 { try samples.withUnsafeBufferPointer { p in try store.append(systemLeft:p.baseAddress!,systemRight:p.baseAddress!,microphone:p.baseAddress!,count:p.count) } }
        let snap = try store.snapshot(seconds: 30)
        precondition(snap.end == store.exportableEnd)
        precondition(snap.validFrames == 30 * 48_000, "\(mode) failed to retain 30 seconds")
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-quick-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at:path) }
        try HybridBuffer.export(snapshot:snap,to:path)
        let output = try AVAudioFile(forReading:path)
        precondition(output.length == 30 * 48_000 && output.processingFormat.channelCount == 3)
    }
    print("30-second quick save preserves exact duration and three channels in all buffer modes")
 }
}
