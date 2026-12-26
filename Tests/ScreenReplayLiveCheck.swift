import Foundation
import AVFoundation
import CoreGraphics
import CoreMedia
import Darwin

enum ReplayError: LocalizedError { case message(String); var errorDescription: String? { if case .message(let s) = self { return s }; return nil } }
func cpuSeconds() -> Double { var r = rusage(); getrusage(RUSAGE_SELF, &r); return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec)/1_000_000 }
@main struct Check {
 static func main() async throws {
  guard CGPreflightScreenCaptureAccess() else { print("Screen capture permission is not available to this test executable"); exit(2) }
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-live-screen-" + UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700]); defer { try? FileManager.default.removeItem(at: directory) }
  let recorder = try ScreenReplay(minutes: 1) { error in fputs("Screen replay stopped: \(error)\n", stderr) }
  try await recorder.start()
  let start=Date(), cpuStart=cpuSeconds()
  try await Task.sleep(nanoseconds: 12_000_000_000)
  let elapsed=Date().timeIntervalSince(start), cpu=cpuSeconds()-cpuStart
  let bytes=recorder.bytesTest(); let audioURL=directory.appendingPathComponent("audio.m4a"), output=directory.appendingPathComponent("clip.mov")
  let format=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:48000,channels:1,interleaved:false)!
  let pcm=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:480000)!; pcm.frameLength=480000
  memset(pcm.floatChannelData![0],0,480000*MemoryLayout<Float>.size)
  do { let audio=try AVAudioFile(forWriting:audioURL,settings:[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:48000,AVNumberOfChannelsKey:1,AVEncoderBitRateKey:64000],commonFormat:.pcmFormatFloat32,interleaved:false); try audio.write(from:pcm) }
  let end=CMClockGetTime(CMClockGetHostTimeClock()).seconds
  let snapshot:ScreenReplay.Snapshot = try await withCheckedThrowingContinuation { c in recorder.snapshot(audioEnd:end,duration:10) { c.resume(with:$0) } }
  let exportStart=Date(); try await ScreenReplay.export(snapshot,audio:audioURL,destination:output); let exportTime=Date().timeIntervalSince(exportStart)
  let asset=AVURLAsset(url:output); let duration=try await asset.load(.duration).seconds
  guard try await asset.loadTracks(withMediaType:.video).count == 1, try await asset.loadTracks(withMediaType:.audio).count == 1 else { fatalError("video or audio missing") }
  var usage=rusage(); getrusage(RUSAGE_SELF,&usage)
  recorder.stopAndWait()
  guard !recorder.existsTest() else { fatalError("Temporary screen history remained after stopping") }
  print(String(format:"Live static-screen test: %.1fs, app process CPU %.2f%% of one core, peak RSS %.1f MiB, temporary video %.2f MB, 10s clip export %.2fs, output duration %.2fs",elapsed,100*cpu/elapsed,Double(usage.ru_maxrss)/1_048_576,Double(bytes)/1_000_000,exportTime,duration))
 }
}
