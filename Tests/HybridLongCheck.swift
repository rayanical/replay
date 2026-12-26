import Foundation
import AVFoundation
import Darwin
func cpuTime() -> Double { var r = rusage(); getrusage(RUSAGE_SELF, &r); return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6 }
@main struct HybridLongCheck {
 static func main() throws {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: "/private/tmp/tf-prototype-fixture.wav"))
    let fixture = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: fixture)
    let c = fixture.floatChannelData!, n = 48_000, duration = Int(fixture.frameLength) / n
    let store = try HybridBuffer(mode: .flac, minutes: 60)
    let start = DispatchTime.now().uptimeNanoseconds, startCPU = cpuTime()
    for second in 0..<3660 {
        if second == 1800 { try store.setMode(.aac) }
        if second == 1810 { try store.setMode(.pcm) }
        if second == 1820 { try store.setMode(.flac) }
        let offset = (second % duration) * n
        try store.append(systemLeft:c[0].advanced(by:offset),systemRight:c[1].advanced(by:offset),microphone:c[2].advanced(by:offset),count:n)
    }
    let cpu = cpuTime() - startCPU, wall = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    let snap = try store.snapshot(minutes: 60)
    precondition(snap.validFrames == 3600 * Int64(n), "wrong history duration")
    var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
    let memory = Double(usage.ru_maxrss) / 1e6
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-hour-\(UUID()).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let saveStart = DispatchTime.now().uptimeNanoseconds, saveCPUStart = cpuTime()
    try HybridBuffer.export(snapshot: snap, to: url)
    let saveWall = Double(DispatchTime.now().uptimeNanoseconds - saveStart) / 1e9, saveCPU = cpuTime() - saveCPUStart
    let result = try AVAudioFile(forReading: url)
    precondition(result.length == snap.validFrames && result.processingFormat.channelCount == 3)
    getrusage(RUSAGE_SELF, &usage)
    print("Simulated 61 minutes, retained 60, three mode changes: processing CPU \(cpu)s (\(cpu / 3660 * 100)% of one core); wall \(wall)s; buffering peak RSS \(memory) MB; save \(saveWall)s wall / \(saveCPU)s CPU; peak RSS with save \(Double(usage.ru_maxrss) / 1e6) MB; exact duration and three channels passed")
 }
}
