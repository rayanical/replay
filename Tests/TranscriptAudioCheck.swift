import Foundation
import AVFoundation
import Darwin
enum ReplayError: LocalizedError { case message(String); var errorDescription: String? { if case .message(let s) = self { return s }; return nil } }
@main struct TranscriptAudioCheck {
 static func main() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: dir) }
  let url = dir.appendingPathComponent("clip.caf")
  let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_3_0_B)!
  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, interleaved: false, channelLayout: layout)
  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 40000)!; buffer.frameLength = 40000
  for i in 0..<40000 { buffer.floatChannelData![0][i] = 0.2; buffer.floatChannelData![1][i] = 0.6; buffer.floatChannelData![2][i] = 0.4 }
  do { let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false); try file.write(from: buffer) }
  guard try TranscriptAudio.sources(url) == ["Microphone", "Computer audio"] else { fatalError("Incorrect source labels") }
  let mic = try TranscriptAudio.samples(url, source: "Microphone"); let system = try TranscriptAudio.samples(url, source: "Computer audio")
  guard abs(mic.count - 40000) < 64, abs(system.count - 40000) < 64, abs(mic[8000]-0.2) < 0.01, abs(system[8000]-0.5) < 0.01 else { fatalError("Source audio was not preserved") }
  let reader = try TranscriptAudioReader(url, source: "Computer audio")
  var streamed = [Float]()
  while let chunk = try reader.next() {
   guard chunk.frameLength <= 16064, let data = chunk.floatChannelData else { fatalError("Invalid streaming buffer") }
   streamed.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(chunk.frameLength)))
  }
  guard streamed == system else { fatalError("Streaming changed converted samples") }
  let doc = TranscriptDocument(version: 1, engine: "test", created: Date(), segments: [.init(source: "Microphone", start: 0, end: 1, text: "test")])
  try TranscriptFiles.write(doc, for: url)
  guard TranscriptFiles.read(url)?.segments.first?.text == "test" else { fatalError("Transcript round trip failed") }
  let permissions = try FileManager.default.attributesOfItem(atPath: TranscriptFiles.url(for: url).path)[.posixPermissions] as! NSNumber
  guard permissions.intValue & 0o777 == 0o600 else { fatalError("Transcript file permissions are too broad") }
  guard TranscriptSearch.matching(doc, query: "  TEST ").count == 1,
        TranscriptSearch.matching(doc, query: "absent").isEmpty,
        TranscriptSearch.matching(doc, query: "  ").isEmpty else { fatalError("Transcript search did not match normalized queries") }
  let crossing = TranscriptDocument(version: 1, engine: "test", created: Date(), segments: [
      .init(source: "Microphone", start: 1, end: 2, text: "A quiet"),
      .init(source: "Computer audio", start: 1.5, end: 2, text: "unrelated"),
      .init(source: "Microphone", start: 2, end: 3, text: "conversation here")])
  guard TranscriptSearch.matching(crossing, query: "QUIET conversation").first?.start == 1 else { fatalError("Search missed a phrase spanning transcript segments") }
  let timing = ScreenCaptionTiming(version: 1, audioOffset: 2, duration: 2.5)
  let overlap = TranscriptDocument(version: 1, engine: "test", created: Date(), segments: [
      .init(source: "Microphone", start: 1, end: 4, text: "hello"),
      .init(source: "Computer audio", start: 3, end: 5, text: "yes"),
      .init(source: "Microphone", start: 0, end: 1, text: "outside"),
      .init(source: "Mixed audio", start: .nan, end: 1, text: "invalid")])
  let expected = "1\n00:00:00,000 --> 00:00:01,000\nMic: hello\n\n2\n00:00:01,000 --> 00:00:02,000\nMic: hello\nComputer: yes\n\n3\n00:00:02,000 --> 00:00:02,500\nComputer: yes\n"
  guard CaptionFiles.render(overlap, timing: timing) == expected else { fatalError("Caption offset, overlap, or clipping failed") }
  let phrase = TranscriptSegment(source: "Microphone", start: 2, end: 4, text: "hello there again", timings: [
    .init(start:2, end:2.2, text:"hello"), .init(start:2.2, end:2.5, text:" there"), .init(start:3.5, end:4, text:" again")])
  let subtitles = CaptionFiles.render(TranscriptDocument(version:1, engine:"test", created:Date(), segments:[phrase]), timing:timing)
  guard subtitles == "1\n00:00:00,000 --> 00:00:00,500\nMic: hello there\n\n2\n00:00:01,500 --> 00:00:02,000\nMic: again\n" else { fatalError("Subtitle phrases lost speech timing") }
  let captionClip = dir.appendingPathComponent("video.m4a")
  FileManager.default.createFile(atPath: captionClip.appendingPathExtension("mov").path, contents: Data())
  try CaptionFiles.writeTiming(timing, for: captionClip)
  try TranscriptFiles.write(TranscriptDocument(version:1,engine:"test",created:Date(),segments:Array(overlap.segments.prefix(2))), for: captionClip)
  guard try CaptionFiles.synchronize(for: captionClip), String(data: try Data(contentsOf: CaptionFiles.subtitleURL(for: captionClip)), encoding:.utf8) == expected else { fatalError("Caption file did not synchronize") }
  guard CaptionFiles.subtitleURL(for: captionClip).lastPathComponent == "video.m4a.srt" else { fatalError("VLC subtitle basename is wrong") }
  let mode = try FileManager.default.attributesOfItem(atPath: CaptionFiles.subtitleURL(for: captionClip).path)[.posixPermissions] as! NSNumber
  guard mode.intValue & 0o777 == 0o600 else { fatalError("Caption permissions are too broad") }
  try TranscriptFiles.write(TranscriptDocument(version:1,engine:"new",created:Date(),segments:[.init(source:"Microphone",start:2,end:3,text:"updated")]), for:captionClip)
  try CaptionFiles.synchronize(for:captionClip)
  guard String(data: try Data(contentsOf:CaptionFiles.subtitleURL(for:captionClip)),encoding:.utf8)?.contains("updated") == true else { fatalError("Retranscription did not update captions") }
  print("Transcription channels, private sidecars, search, caption offsets, overlap, and regeneration passed")
 }
}
