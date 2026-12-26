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
        for _ in 0..<4 { try output.write(from:buffer) }
    }
    try createFixture()
    let clip = SavedClip(url:url, date:Date(), bytes:0, duration:4)
    let library = ClipLibrary.shared
    library.seek(clip, to:1.25)
    precondition(library.loaded == url && library.playing == nil && abs(library.playbackPosition - 1.25) < 0.05)
    library.setPlaybackVolumeForTest(0)
    library.togglePlayback(clip)
    precondition(library.playing == url)
    RunLoop.main.run(until:Date().addingTimeInterval(0.5))
    precondition(library.playbackPosition > 1.25, "playback timer did not update")
    library.togglePlayback(clip)
    let paused = library.playbackPosition
    precondition(library.playing == nil && paused > 1.25)
    library.seek(clip, to:2.5); precondition(abs(library.playbackPosition - 2.5) < 0.05)
    library.seek(clip, to:-5); precondition(library.playbackPosition == 0)
    library.seek(clip, to:99); precondition(abs(library.playbackPosition - 4) < 0.05)
    library.stopPlayback(); precondition(library.loaded == nil && library.playbackPosition == 0)
    print("Playback seek, elapsed time, pause/resume state, and bounds passed")
 }
}
