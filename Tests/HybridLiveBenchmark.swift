import Foundation
import AVFoundation
import Darwin
import Synchronization
private final class Failure { let flag = Atomic<Bool>(false) }
private func cpu() -> Double { var x = rusage(); getrusage(RUSAGE_SELF, &x); return Double(x.ru_utime.tv_sec + x.ru_stime.tv_sec) + Double(x.ru_utime.tv_usec + x.ru_stime.tv_usec) / 1e6 }
@main struct HybridLiveBenchmark {
 static func main() throws {
    let mode = BufferMode(rawValue: CommandLine.arguments[1])!, failure = Failure()
    let engine = try CaptureEngine(minutes: 1, mode: mode) { _ in failure.flag.store(true, ordering: .releasing) }
    try engine.start(); defer { _ = engine.stop() }
    sleep(2)
    let start = DispatchTime.now().uptimeNanoseconds, initial = cpu()
    sleep(20)
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9, percent = (cpu() - initial) / elapsed * 100
    guard !failure.flag.load(ordering: .acquiring) else { throw ReplayError.message("Live capture failed") }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-device-benchmark-\(UUID()).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let semaphore = DispatchSemaphore(value: 0); var result: Result<Void, Error>?
    let saveStart = DispatchTime.now().uptimeNanoseconds
    engine.saveLast(minutes: 1, to: url) { result = $0; semaphore.signal() }
    guard semaphore.wait(timeout: .now() + 30) == .success, let result else { throw ReplayError.message("Live save timed out") }
    try result.get(); let save = Double(DispatchTime.now().uptimeNanoseconds - saveStart) / 1e9
    let file = try AVAudioFile(forReading: url)
    guard file.processingFormat.channelCount == 3, file.length > 15 * 48_000 else { throw ReplayError.message("Incomplete live clip") }
    print("mode=\(mode.rawValue) CPU_one_core_percent=\(percent) live_seconds=\(elapsed) clip_seconds=\(Double(file.length)/48000) save_seconds=\(save)")
 }
}
