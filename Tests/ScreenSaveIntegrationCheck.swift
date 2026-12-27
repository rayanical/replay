import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import CoreGraphics
import Darwin

@main struct Check {
 @MainActor static func main() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-save-integration-" + UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? FileManager.default.removeItem(at: dir) }
  setenv("TIMEFOLD_TEST_CLIPS_DIRECTORY", dir.path, 1)
  let base = CMClockGetTime(CMClockGetHostTimeClock()).seconds
  let nanos = UInt64((base * 1_000_000_000).rounded())
  let long = CommandLine.arguments.contains("--reconnect")
  let audio = try CaptureEngine(minutes: long ? 15 : 1, mode: .pcm) { message in fputs("Audio test error: \(message)\n", stderr) }
  try audio.configureTest(outputRate: 48000, micRate: 48000, systemStartNanos: nanos, micStartNanos: nanos)
  defer { audio.stopTest() }
  let data = (0..<4800).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48000) * 0.2) }
  let silence = Array(repeating: Float.zero, count: data.count)
  for i in 0..<(long ? 1210 : 30) {
   var mic = i < (long ? 794 : 18) ? silence : data
   if i == (long ? 793 : 17) { mic.replaceSubrange(2400..<4800, with: data[2400..<4800]) }
   audio.injectTest(system: data, microphone: mic)
  }
  let screen = try ScreenReplay(minutes: 1) { message in fputs("Screen test error: \(message)\n", stderr) }
  screen.configureTest(width: 320, height: 180); defer { screen.stopAndWait() }
  // The long fixture simulates a static display reconnecting at audio second 78.
  let frames = long ? [79 * 15, 80 * 15, 121 * 15] : Array(21..<45)
  for i in frames {
   var pixel: CVPixelBuffer?; guard CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel) == kCVReturnSuccess, let pixel else { fatalError("pixel buffer") }
   CVPixelBufferLockBaseAddress(pixel, []); memset(CVPixelBufferGetBaseAddress(pixel), i < 22 ? 20 : 230, CVPixelBufferGetDataSize(pixel)); CVPixelBufferUnlockBaseAddress(pixel, [])
   var desc: CMVideoFormatDescription?; CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescriptionOut: &desc)
   var time=CMSampleTimingInfo(duration: CMTime(value:1,timescale:15),presentationTimeStamp: CMTime(seconds:base + Double(i)/15,preferredTimescale:48000),decodeTimeStamp:.invalid)
   var sample: CMSampleBuffer?; CMSampleBufferCreateReadyWithImageBuffer(allocator:kCFAllocatorDefault,imageBuffer:pixel,formatDescription:desc!,sampleTiming:&time,sampleBufferOut:&sample)
   screen.feedTest(sample!); try await Task.sleep(nanoseconds: 60_000_000)
  }
  let model = ReplayModel.shared
  model.automaticallyTranscribe = false
  model.setAudioEnabled(true)
  model.setScreenEnabled(true)
  model.configureScreenSaveTest(capture: audio, screen: screen)
  model.quickSeconds = long ? 120 : 2
  for _ in 0..<100 where model.timeline == nil { try await Task.sleep(for: .milliseconds(10)) }
  if long {
   precondition(model.timeline?.summary == "2 min audio · final 42 sec on screen", model.timeline?.summary ?? "missing preview")
   model.quickSeconds = 30
   precondition(model.timeline?.summary == "30 sec audio + screen")
   model.quickSeconds = 120
   model.remainingSpace = { _ in 0 }
   model.save(seconds: 120)
   precondition(!model.isSaving && model.lastSaved == nil && model.saveFailed && model.quickSeconds == 120)
   model.remainingSpace = { _ in nil }
  }
  model.save(seconds: model.quickSeconds)
  model.save(seconds: 1)
  let deadline=Date().addingTimeInterval(30)
  while Date() < deadline {
   if let saved=model.lastSaved, !model.isSaving, !ClipLibrary.shared.screenExports.contains(saved), FileManager.default.fileExists(atPath:saved.appendingPathExtension("mov").path) {
    let asset=AVURLAsset(url:saved.appendingPathExtension("mov")); let duration=try await asset.load(.duration).seconds
    guard try await asset.loadTracks(withMediaType:.video).count == 1, try await asset.loadTracks(withMediaType:.audio).count == 1, abs(duration - (long ? 42 : 1.6)) < 0.05 else { fatalError("Screen save did not trim to the shared media range") }
    let audioFile = try AVAudioFile(forReading: saved.appendingPathExtension("mov"), commonFormat: .pcmFormatFloat32, interleaved: false)
    guard audioFile.processingFormat.channelCount == 3,
          let pcm = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: 48_000) else {
     fatalError("Screen save did not preserve separate channels")
    }
    try audioFile.read(into: pcm)
    guard let mic = pcm.floatChannelData?[0],
          let sample = (0..<Int(pcm.frameLength)).first(where: { abs(mic[$0]) > 0.1 }),
          abs(Double(sample) / 48_000 - 0.35) < 0.02 else {
     fatalError("Screen clip moved the audible marker")
    }
    if long {
     let original = try AVAudioFile(forReading: saved)
     let outputs = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
     guard original.length == 120 * 48000, outputs.filter({ $0.pathExtension == "m4a" }).count == 1,
           let timing = CaptionFiles.readTiming(for: saved), abs(timing.audioOffset - 78) < 0.001,
           model.latestSummary == "2 min audio · final 42 sec on screen", model.isRunning else {
      fatalError("Saved media differs from the reconnect preview")
     }
     for _ in 0..<100 where ClipLibrary.shared.clips.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
     precondition(ClipLibrary.shared.clips.contains { $0.url == saved }, "Latest clip and library must use the same URL")
     let library = ClipLibrary.shared
     let review = library.clips.first { $0.url == saved }!
     let originalBytes = try Data(contentsOf: saved)
     for start in [0.0, 65, 90] {
       let copy = try await ClipOperations.trim(review, range: start..<(start + 30))
       let trimmed = try AVAudioFile(forReading: copy)
       precondition(trimmed.length == 30 * 48000)
       let movie = copy.appendingPathExtension("mov")
       if start == 0 {
         precondition(!FileManager.default.fileExists(atPath: movie.path))
       } else {
         let expected = start == 65 ? 17.0 : 30.0
         guard let timing = CaptionFiles.readTiming(for: copy) else { fatalError("Missing timing") }
         precondition(abs(timing.audioOffset - (30 - expected)) < 0.01)
         let output = AVURLAsset(url: movie)
         let duration = try await output.load(.duration).seconds
         precondition(abs(duration - expected) < 0.08, "Wrong video duration: \(duration)")
         let generator = AVAssetImageGenerator(asset: output)
         let frame = try await generator.image(at: .zero)
         precondition(frame.image.width == 320)
       }
     }
     let after = try Data(contentsOf: saved)
     precondition(after == originalBytes && model.isRunning)
     library.seek(review, to: 74)
     library.setPlaybackVolumeForTest(0)
     for _ in 0..<250 where library.player.currentItem?.status != .readyToPlay { try await Task.sleep(for: .milliseconds(20)) }
     guard let composition = library.player.currentItem?.asset as? AVComposition else { fatalError("No synchronized player") }
     let sound = try await composition.loadTracks(withMediaType: .audio)
     let picture = try await composition.loadTracks(withMediaType: .video)
     precondition(sound.count == 1 && picture.count == 1)
     let decoded = try await AVAssetImageGenerator(asset: composition).image(at: CMTime(seconds: 80, preferredTimescale: 600))
     precondition(decoded.image.width == 320)
     for running in [false, true] {
       if running { library.togglePlayback(review) }
       for second in [74.0, 80, 74] {
         library.seek(review, to: second)
         for _ in 0..<100 where abs(library.player.currentTime().seconds - second) > 0.1 { try await Task.sleep(for: .milliseconds(10)) }
         precondition(abs(library.player.currentTime().seconds - second) < 0.15)
         precondition((library.playing != nil) == running)
         if second == 74 { precondition(library.screenTime == nil) }
         else { precondition(abs((library.screenTime ?? -1) - 2) < 0.15) }
       }
     }
     library.stopPlayback()
     let frame = try await AVAssetImageGenerator(asset: asset).image(at: CMTime(seconds: 2, preferredTimescale: 600))
     precondition(frame.image.width == 320)
     model.setAudioEnabled(false)
     defer { model.setAudioEnabled(true); model.setScreenEnabled(false) }
     for _ in 0..<100 where !model.canSave { try await Task.sleep(for: .milliseconds(20)) }
     precondition(!ReplayModel().audioEnabled && model.screenOnly && model.screenIsRecording && model.previousSeconds > 0)
     model.save(seconds: 30)
     for _ in 0..<500 where model.isSaving { try await Task.sleep(for: .milliseconds(20)) }
     guard let silent = model.lastSaved, silent.pathExtension == "mov", !silent.lastPathComponent.hasSuffix(".m4a.mov") else {
       fatalError(model.saveNotice ?? "No silent clip")
     }
     let movie = AVURLAsset(url: silent)
     guard try await movie.loadTracks(withMediaType: .audio).isEmpty,
           try await movie.loadTracks(withMediaType: .video).count == 1,
           abs(try await movie.load(.duration).seconds - 30) < 0.05 else { fatalError("Invalid silent movie") }
     for _ in 0..<100 where !ClipLibrary.shared.clips.contains(where: { $0.url == silent }) { try await Task.sleep(for: .milliseconds(20)) }
     precondition(ClipLibrary.shared.clips.count == 5 && ClipLibrary.shared.clips.contains { $0.url == silent })
     let silentClip = library.clips.first { $0.url == silent }!
     precondition(ClipFilter.screen.includes(silentClip) && !ClipFilter.audio.includes(silentClip))
     let cut = try await ClipOperations.trim(silentClip, range: 2.5..<8)
     let trimmedMovie = AVURLAsset(url: cut)
     guard try await trimmedMovie.loadTracks(withMediaType: .audio).isEmpty,
           abs(try await trimmedMovie.load(.duration).seconds - 5.5) < 0.08 else { fatalError("Invalid silent trim") }
     library.seek(silentClip, to: 5)
     for _ in 0..<250 where library.player.currentItem?.status != .readyToPlay { try await Task.sleep(for: .milliseconds(20)) }
     precondition(library.screenTime == 5 && library.player.currentItem?.status == .readyToPlay)
     library.stopPlayback()
     try FileManager.default.removeItem(at: CaptionFiles.timingURL(for: saved))
     let untimed = await ReviewMedia.load(review)
     precondition(untimed.screen == nil)
     try CaptionFiles.writeTiming(timing, for: saved)
     try FileManager.default.removeItem(at: review.movieURL)
     let missing = await ReviewMedia.load(review)
     precondition(missing.screen == nil)
     library.refresh()
     for _ in 0..<100 where library.refreshing { try await Task.sleep(for: .milliseconds(20)) }
     let changed = library.clips.first { $0.url == saved }!
     precondition(changed.revision != review.revision && !changed.hasScreen)
     model.setScreenEnabled(false)
     precondition(!model.isRunning && model.hasFrozenHistory && !model.screenEnabled && !model.audioEnabled)
     model.discardPrevious()
     print("Screen only: 30 seconds, one video track, zero audio tracks, standalone library entry, both off pauses")
     print("Reconnect: 120 s audio, \(duration) s video at \(timing.audioOffset) s, one save, low space handled")
     return
    }
    let info=try saved.resourceValues(forKeys:[.fileSizeKey,.contentModificationDateKey])
    let clip=SavedClip(url:saved,date:info.contentModificationDate ?? .distantPast,bytes:Int64(info.fileSize ?? 0),duration:duration)
    try TranscriptFiles.write(TranscriptDocument(version:1,engine:"test",created:Date(),segments:[.init(source:"Microphone",start:0.75,end:1,text:"example")]),for:saved)
    guard let timing = CaptionFiles.readTiming(for: saved), abs(timing.audioOffset - 0.4) < 0.001,
          try CaptionFiles.synchronize(for: saved),
          try String(contentsOf: CaptionFiles.subtitleURL(for: saved), encoding: .utf8) == "1\n00:00:00,350 --> 00:00:00,600\nMic: example\n" else {
     fatalError("Caption timestamps did not follow the trimmed audio")
    }
    ClipLibrary.shared.editTitle(clip, to: "Synthetic sync marker")
    guard ClipTitles.read(for: saved) == "Synthetic sync marker" else { fatalError("Title was not persisted") }
    ClipLibrary.shared.rename(clip,to:"Renamed synthetic clip")
    let renamed=dir.appendingPathComponent("Renamed synthetic clip.m4a")
    guard FileManager.default.fileExists(atPath:renamed.path), FileManager.default.fileExists(atPath:renamed.appendingPathExtension("mov").path), TranscriptFiles.read(renamed) != nil, CaptionFiles.readTiming(for:renamed) != nil, FileManager.default.fileExists(atPath:CaptionFiles.subtitleURL(for:renamed).path), !FileManager.default.fileExists(atPath:saved.path) else { fatalError("Rename did not keep audio, video and transcript together") }
    precondition(model.lastSaved == renamed)
    guard ClipTitles.read(for: renamed) == "Synthetic sync marker", ClipTitles.read(for: saved) == nil else {
     fatalError("Rename did not keep the title with the clip")
    }
    print("Save aligns captions and video; rename keeps audio, video, transcript, timing and captions together")
    let unavailable = try ScreenReplay(minutes: 1) { _ in }
    defer { unavailable.stopAndWait() }
    model.configureScreenSaveTest(capture: audio, screen: unavailable)
    model.save(seconds: 1)
    let retryDeadline = Date().addingTimeInterval(10)
    while Date() < retryDeadline {
     if let fallback = model.lastSaved, fallback != renamed, !model.isSaving,
        !ClipLibrary.shared.screenExports.contains(fallback) {
      let recovered = try AVAudioFile(forReading: fallback)
      guard model.isRunning, model.error == nil, model.saveNotice?.contains("Audio saved, but screen replay failed") == true,
            recovered.processingFormat.channelCount == 3, recovered.length == 48_000,
            !FileManager.default.fileExists(atPath: fallback.appendingPathExtension("mov").path) else {
       fatalError("Failed video snapshot hid or damaged the saved audio")
      }
      print("A failed screen snapshot leaves the audio playable and recording active")
      model.toggle()
      let pauseDeadline = Date().addingTimeInterval(5)
      while model.isFreezing && Date() < pauseDeadline { try await Task.sleep(for: .milliseconds(20)) }
      precondition(!model.isRunning && model.hasFrozenHistory && model.canSave)
      precondition(model.selectedDuration == min(model.quickSeconds, model.availableSeconds))
      precondition(model.archiveHistoryTest() && model.previousSeconds > 0 && !model.canSave)
      model.savePrevious()
      let saveDeadline = Date().addingTimeInterval(5)
      while model.isSaving && Date() < saveDeadline { try await Task.sleep(for: .milliseconds(20)) }
      guard let previous = model.lastSaved, previous != fallback, model.previousSeconds > 0,
            try AVAudioFile(forReading: previous).length > 2 * 48000 else {
          fatalError("Failed video export lost previous audio")
      }
      model.discardPrevious()
      precondition(model.previousSeconds == 0)
      print("Paused history survived resume and video failure until explicit discard")

      let next = try CaptureEngine(minutes: 1, mode: .flac) { _ in }
      try next.configureTest(outputRate: 48000, micRate: 48000, systemStartNanos: nanos, micStartNanos: nanos)
      for _ in 0..<30 { next.injectTest(system: silence, microphone: silence) }
      model.configureScreenSaveTest(capture: next, screen: nil)
      model.toggle()
      let freezeDeadline = Date().addingTimeInterval(5)
      while model.isFreezing && Date() < freezeDeadline { try await Task.sleep(for: .milliseconds(20)) }
      precondition(model.canSave && model.archiveHistoryTest())
      model.savePrevious()
      let completeDeadline = Date().addingTimeInterval(5)
      while model.isSaving && Date() < completeDeadline { try await Task.sleep(for: .milliseconds(20)) }
      guard let complete = model.lastSaved, complete != previous, model.previousSeconds == 0,
            model.justSaved, try AVAudioFile(forReading: complete).length > 2 * 48000 else {
          fatalError("A successful save should release the previous session")
      }
      print("Silent FLAC history saves and releases the previous session")
      return
     }
     try await Task.sleep(nanoseconds: 100_000_000)
    }
    fatalError("Audio fallback save timed out")
   }
   if let error=model.error { fatalError("Screen save failed: \(error)") }
   try await Task.sleep(nanoseconds:100_000_000)
  }
  fatalError("Screen save timed out")
 }
}
