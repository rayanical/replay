import Foundation
import AVFoundation
import AudioToolbox

@main struct ClipOperationsCheck {
 static func main() throws {
    let rate: Int64 = 48_000
    let rollout = ExcerptRange(match: 74, duration: 284, screen: [78..<120])
    precondition(rollout.audio == (59 * rate)..<(89 * rate))
    precondition(rollout.preview == "0:59–1:29 · 0:30 audio · Screen in copy 0:19–0:30")
    func cut(_ time: Double) -> [Range<Int64>] {
        ExcerptRange(match: time, duration: 120, screen: [78..<120]).screen
    }
    precondition(cut(0).isEmpty && cut(63).isEmpty)
    precondition(cut(80) == [(13 * rate)..<(30 * rate)])
    precondition(cut(120) == [0..<(30 * rate)])
    let short = ExcerptRange(match: 1, duration: 9.5, screen: [0..<1, 4.25..<12])
    precondition(short.audio == 0..<456_000 && short.screen == [0..<48_000, 204_000..<456_000])
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-clip-ops-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("Original.m4a")
    let store = try SegmentStore(sampleRate: 48_000, minutes: 1)
    let n=48_000
    func tone(_ frequency: Double, _ amplitude: Double) -> [Float] { (0..<n).map { Float(sin(2 * Double.pi * frequency * Double($0) / Double(n)) * amplitude) } }
    let left=tone(400,0.2), right=tone(800,0.2), mic=tone(1200,0.2)
    for second in 0..<12 {
        let gain: Float = second < 2 ? 0.4 : (second < 7 ? 1 : 1.75)
        try store.append(systemLeft:left.map { $0 * gain },systemRight:right.map { $0 * gain },microphone:mic.map { $0 * gain })
    }
    try SegmentStore.export(snapshot:store.finishedSnapshot(minutes:1),to:source)
    let original = try Data(contentsOf:source)
    let excerpt = directory.appendingPathComponent("Excerpt.m4a")
    try ClipOperations.trimAudio(source, range: 1.25..<3.75, to: excerpt)
    let decoded = try AVAudioFile(forReading: excerpt)
    precondition(decoded.length == 120_000 && decoded.processingFormat.channelCount == 3)
    let samples = AVAudioPCMBuffer(pcmFormat: decoded.processingFormat, frameCapacity: 120_000)!
    try decoded.read(into: samples)
    precondition(samples.frameLength == 120_000)
    for channel in 0..<3 {
        let data = samples.floatChannelData![channel]
        let frequency = [1200.0, 400, 800][channel]
        var sine = 0.0, cosine = 0.0
        for frame in 48_000..<96_000 {
            let phase = 2 * Double.pi * frequency * Double(frame) / 48_000
            sine += Double(data[frame]) * sin(phase)
            cosine += Double(data[frame]) * cos(phase)
        }
        precondition(hypot(sine, cosine) / 24_000 > 0.15, "Trim changed channel order")
        let onset = (0..<120_000).first { abs(data[$0]) > 0.14 } ?? -1
        precondition(abs(onset - 36_000) < 200, "Shifted audio boundary: \(onset)")
    }
    let stereo = try ClipOperations.stereoCopy(of:source)
    let compact = try ClipOperations.stereoCopy(of: source, quality: .compact)
    let standardBytes = try Data(contentsOf: stereo).count
    let compactBytes = try Data(contentsOf: compact).count
    print("Stereo AAC bytes, standard \(standardBytes), compact \(compactBytes)")
    precondition(compactBytes < standardBytes, "compact copy grew")
    for copy in [stereo, compact] {
        let stereoFile = try AVAudioFile(forReading:copy, commonFormat:.pcmFormatFloat32, interleaved:false)
        precondition(stereoFile.processingFormat.channelCount == 2 && abs(stereoFile.length - 12 * Int64(n)) <= 2048, "stereo duration or channel count wrong")
        stereoFile.framePosition = 3 * Int64(n)
        let buffer=AVAudioPCMBuffer(pcmFormat:stereoFile.processingFormat,frameCapacity:AVAudioFrameCount(n))!
        try stereoFile.read(into:buffer,frameCount:AVAudioFrameCount(n))
        let channels=buffer.floatChannelData!, frames=Int(buffer.frameLength)
        func strength(_ channel: Int, _ hz: Double) -> Double { var x=0.0,y=0.0;for i in 0..<frames {let p=2*Double.pi*hz*Double(i)/Double(n);x+=Double(channels[channel][i])*sin(p);y+=Double(channels[channel][i])*cos(p)};return hypot(x,y)*2/Double(frames) }
        let ll=strength(0,400),rr=strength(1,800),ml=strength(0,1200),mr=strength(1,1200)
        precondition(ll > 0.05 && rr > 0.05 && ml > 0.04 && mr > 0.04, "stereo mix lost a source \(ll),\(rr),\(ml),\(mr)")
    }
    let after = try Data(contentsOf:source)
    precondition(after == original, "original changed")
    for url in [stereo, compact] {let mode=(try FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as! NSNumber).intValue;precondition(mode & 0o077 == 0,"clip is not private")}
    print("Stereo copy preserves mic and stereo sources; originals and privacy passed")
 }
}
