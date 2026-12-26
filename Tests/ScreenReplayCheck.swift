import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import CoreGraphics
import ScreenCaptureKit

enum ReplayError: LocalizedError { case message(String); var errorDescription: String? { if case .message(let s) = self { return s }; return nil } }
@main struct Check {
 static func main() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-screen-test-" + UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false); defer { try? FileManager.default.removeItem(at: dir) }
  let shifted = CommandLine.arguments.contains("--shifted")
  let output = dir.appendingPathComponent("screen.mov"), audioURL = dir.appendingPathComponent("audio.m4a")
  let rate = 48000.0, samples = AVAudioFrameCount(rate * 6)
  let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_3_0_B)!
  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: false, channelLayout: layout)
  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: samples)!; pcm.frameLength = samples
  for i in 0..<Int(samples) { pcm.floatChannelData![0][i] = i >= (shifted ? 134400 : 144000) ? 0.4 : 0; pcm.floatChannelData![1][i] = 0; pcm.floatChannelData![2][i] = 0 }
  do { let file = try AVAudioFile(forWriting: audioURL, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 3, AVChannelLayoutKey: Data(bytes: layout.layout, count: MemoryLayout<AudioChannelLayout>.size), AVEncoderBitRateKey: 192000], commonFormat: .pcmFormatFloat32, interleaved: false); try file.write(from: pcm) }
  let screenFormat: ScreenReplay.Format = CommandLine.arguments.contains("--hevc") ? .hevc : .h264
  let recorder = try ScreenReplay(minutes: 1, format: screenFormat) { message in fputs("screen test failed: \(message)\n", stderr) }
  defer { if recorder.existsTest() { recorder.stopAndWait() } }
  recorder.configureTest(width: 320, height: 180)
  let base = CMClockGetTime(CMClockGetHostTimeClock()).seconds
  for i in 0..<90 {
   var pixel: CVPixelBuffer?
   guard CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel) == kCVReturnSuccess, let pixel else { fatalError("pixel buffer") }
   CVPixelBufferLockBaseAddress(pixel, [])
   memset(CVPixelBufferGetBaseAddress(pixel), i < 45 ? 20 : 230, CVPixelBufferGetDataSize(pixel))
   CVPixelBufferUnlockBaseAddress(pixel, [])
   var desc: CMVideoFormatDescription?; CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescriptionOut: &desc)
   var time = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 15), presentationTimeStamp: CMTime(seconds: base + Double(i)/15, preferredTimescale: 48000), decodeTimeStamp: .invalid)
   var sample: CMSampleBuffer?; CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescription: desc!, sampleTiming: &time, sampleBufferOut: &sample)
   if i == 45 { recorder.rotateTest(at: base + 3) }
   recorder.feedTest(sample!)
   try await Task.sleep(nanoseconds: 60_000_000)
  }
  if CommandLine.arguments.contains("--freeze") { recorder.freeze() }
  let snapshot: ScreenReplay.Snapshot = try await withCheckedThrowingContinuation { continuation in recorder.snapshot(audioEnd: base + 6, duration: 6) { continuation.resume(with: $0) } }
  try await ScreenReplay.export(snapshot, audio: audioURL, destination: output)
  let asset = AVURLAsset(url: output)
  let videoTracks = try await asset.loadTracks(withMediaType: .video)
  guard videoTracks.count == 1, try await asset.loadTracks(withMediaType: .audio).count == 1 else { fatalError("Missing exported video or audio") }
  let descriptions = try await videoTracks[0].load(.formatDescriptions)
  let expectedCodec = screenFormat == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
  precondition(!descriptions.isEmpty && descriptions.allSatisfy { CMFormatDescriptionGetMediaSubType($0) == expectedCodec })
  let seconds = try await asset.load(.duration).seconds
  guard abs(seconds - 6) < 0.2 else { fatalError("Wrong duration: \(seconds)") }
  let reader = try AVAssetReader(asset: asset)
  let frames = AVAssetReaderTrackOutput(track: videoTracks[0], outputSettings: [
   kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
  ])
  reader.add(frames)
  guard reader.startReading() else { throw reader.error ?? ReplayError.message("Could not decode exported video") }
  var videoOnset: Double?
  var sawDarkFrame = false
  while let frame = frames.copyNextSampleBuffer(), let pixels = CMSampleBufferGetImageBuffer(frame) {
   guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else {
    throw ReplayError.message("Could not read exported frame")
   }
   let green = CVPixelBufferGetBaseAddress(pixels)?.load(fromByteOffset: 1, as: UInt8.self)
   CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
   guard let green else { throw ReplayError.message("Exported frame has no pixels") }
   if green < 64 { sawDarkFrame = true }
   if green > 192, videoOnset == nil {
    guard sawDarkFrame else { throw ReplayError.message("Exported video started after the flash") }
    videoOnset = CMSampleBufferGetPresentationTimeStamp(frame).seconds
   }
  }
  guard reader.status == .completed, let videoOnset else {
   throw reader.error ?? ReplayError.message("Missing exported video marker")
  }
  let audio = try AVAudioFile(forReading: output, commonFormat: .pcmFormatFloat32, interleaved: false)
  guard audio.processingFormat.channelCount == 3 else { fatalError("Separated audio channels were not preserved") }
  let decoded = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length))!; try audio.read(into: decoded)
  guard let samples = decoded.floatChannelData?[0], decoded.frameLength > 180000 else { fatalError("Audio missing from screen clip") }
  guard abs(samples[124800]) < 0.1, abs(samples[153600]) > 0.2 else { fatalError("Audio marker was lost or misaligned") }
  guard let onset = (124800..<153600).first(where: { abs(samples[$0]) > 0.2 }) else { fatalError("Missing audio marker") }
  let skew = videoOnset - Double(onset) / rate
  let tolerance = 1.0 / 15 + 0.002
  let expectedSkew = shifted ? 0.2 : 0
  let expectedRange = (expectedSkew - 0.002)...(expectedSkew + tolerance)
  print(String(format: "Decoded flash minus audio onset: %.1f ms", skew * 1000))
  guard expectedRange.contains(skew), (abs(skew) > tolerance) == shifted else {
   throw ReplayError.message(String(format: "Unexpected marker skew %.1f ms with %.0f ms injected", skew * 1000, expectedSkew * 1000))
  }
  recorder.stopAndWait()
  guard !recorder.existsTest() else { fatalError("Temporary screen history remained after stopping") }
  print("Screen segment snapshot, matching audio/video markers, duration and cleanup passed")
 }
}
