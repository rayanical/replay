import Foundation
import AVFoundation
import AppKit
@main struct PlaybackSeekCheck {
 static func main() throws {
    _ = NSApplication.shared
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-seek-\(UUID()).wav")
    defer { try? FileManager.default.removeItem(at:url) }
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    func createFixture() throws {
        let output = try AVAudioFile(forWriting:url, settings:format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat:format, frameCapacity:48_000)!
        buffer.frameLength = 48_000
        buffer.floatChannelData![0].update(repeating: 0, count: 48_000)
        for second in 0..<4 {
            buffer.floatChannelData![0][1000] = second == 2 ? 0.5 : 0
            try output.write(from:buffer)
        }
    }
    try createFixture()
    let clip = SavedClip(url:url, date:Date(), bytes:0, duration:4)
    let peaks = try ReviewMedia.waveform(url)
    precondition(peaks.count == 512 && peaks.firstIndex(of: 0.5) == 258 && peaks.max() == 0.5)
    precondition(ClipFilter.audio.includes(clip) && !ClipFilter.screen.includes(clip))
    let doc = TranscriptDocument(version: 1, engine: "test", created: Date(), segments: [
        .init(source: "Computer", start: 0, end: 4, text: "First. Next?", timings: [
            .init(start: 0, end: 1, text: "First."), .init(start: 2, end: 4, text: " Next?")
        ])
    ])
    precondition(doc.reviewSentences.map(\.start) == [0, 2])
    let trimmed = doc.trimmed(to: 1.5..<4)
    precondition(trimmed.segments.count == 1 && trimmed.segments[0].text == " Next?" && trimmed.segments[0].start == 0.5)
    let library = ClipLibrary.shared
    library.seek(clip, to:1.25)
    precondition(library.loaded == url && library.playing == nil && abs(library.playbackPosition - 1.25) < 0.05)
    library.setPlaybackVolumeForTest(0)
    library.togglePlayback(clip)
    precondition(library.playing == url)
    let deadline = Date().addingTimeInterval(5)
    while library.playbackPosition <= 1.25 && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.025))
    }
    precondition(library.playbackPosition > 1.25, "playback timer did not update")
    library.togglePlayback(clip)
    let paused = library.playbackPosition
    precondition(library.playing == nil && paused > 1.25)
    library.seek(clip, to:2.5); precondition(abs(library.playbackPosition - 2.5) < 0.05)
    library.seek(clip, to:-5); precondition(library.playbackPosition == 0)
    library.seek(clip, to:99); precondition(abs(library.playbackPosition - 4) < 0.05)
    library.beginTrim(clip)
    precondition(library.trimRange == 0..<4)
    library.updateTrim(clip, range: 1.5..<1.8)
    library.seek(clip, to: 0)
    precondition(library.playbackPosition == 1.5)
    library.togglePlayback(clip)
    let previewDeadline = Date().addingTimeInterval(3)
    while library.playing != nil && Date() < previewDeadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.025))
    }
    precondition(library.playing == nil && library.playbackPosition == 1.8)
    library.cancelTrim()
    library.seek(clip, to: 3)
    precondition(library.playbackPosition == 3 && library.player.currentItem?.forwardPlaybackEndTime.isValid == false)
    library.stopPlayback(); precondition(library.loaded == nil && library.playbackPosition == 0)
    print("Playback seek, elapsed time, pause/resume state, and bounds passed")
 }
}
