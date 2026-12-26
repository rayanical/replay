import Foundation
import AVFoundation
import AudioToolbox

@main struct ClipOperationsCheck {
 static func main() throws {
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
