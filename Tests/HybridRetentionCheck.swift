import Foundation
import AVFoundation
import AudioToolbox
@main struct HybridRetentionCheck {
 static func main() throws {
    let values = (0..<48_000).map { Float(sin(Double($0) * 2 * .pi * 440 / 48_000) * 0.2) }
    for oldMode in [BufferMode.aac, .pcm, .flac] {
        let buffer = try HybridBuffer(mode: oldMode, minutes: 1)
        func append(_ seconds: Int) throws { for _ in 0..<seconds { try values.withUnsafeBufferPointer { p in try buffer.append(systemLeft:p.baseAddress!,systemRight:p.baseAddress!,microphone:p.baseAddress!,count:p.count) } } }
        try append(50); try buffer.setMode(oldMode == .flac ? .pcm : .flac); try append(20)
        let snapshot = try buffer.snapshot(minutes: 1)
        precondition(snapshot.validFrames == 60 * 48_000 && snapshot.epochs.first!.start == 10 * 48_000, "expired \(oldMode) history retained")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-retention-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try HybridBuffer.export(snapshot: snapshot, to: url)
        let result = try AVAudioFile(forReading: url)
        precondition(result.length == snapshot.validFrames)
    }
    // AAC-only clips shorter than the retained history should still be muxed directly.
    let aac = try HybridBuffer(mode: .aac, minutes: 2)
    for _ in 0..<90 { try values.withUnsafeBufferPointer { p in try aac.append(systemLeft:p.baseAddress!,systemRight:p.baseAddress!,microphone:p.baseAddress!,count:p.count) } }
    let short = try aac.snapshot(minutes: 1)
    guard short.epochs.count == 1, case .aac(let original) = short.epochs[0].content else { fatalError("Missing AAC epoch") }
    let direct = SegmentStore.dropping(short.start - short.epochs[0].start, from: original)
    let directURL = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-direct-aac-\(UUID()).m4a")
    defer { try? FileManager.default.removeItem(at: directURL) }
    try HybridBuffer.export(snapshot:short,to:directURL)
    var file: AudioFileID?
    precondition(AudioFileOpenURL(directURL as CFURL, .readPermission, 0, &file) == noErr && file != nil)
    var data = [UInt8](repeating: 0, count: 8192), byteCount: UInt32 = 8192, packetCount: UInt32 = 1
    var description = AudioStreamPacketDescription()
    let status = data.withUnsafeMutableBytes { AudioFileReadPacketData(file!, false, &byteCount, &description, 0, &packetCount, $0.baseAddress!) }
    AudioFileClose(file!)
    precondition(status == noErr && packetCount == 1 && Data(data.prefix(Int(byteCount))) == direct.packets[0], "AAC-only export re-encoded a packet")
    print("Expired history released across modes; short AAC-only clips retain direct packet export")
 }
}
