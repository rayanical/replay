import Foundation
import AVFoundation
import AppKit

@main struct AutomaticTranscriptionCheck {
    static func main() throws {
        guard #available(macOS 26, *) else { print("Automatic transcription check skipped on macOS before 26"); return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-auto-check-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000)!; buffer.frameLength = 16000
        for i in 0..<16000 { buffer.floatChannelData![0][i] = 0 }
        let urls = (0..<2).map { directory.appendingPathComponent("clip-\($0).caf") }
        for url in urls { let output = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false); try output.write(from: buffer) }
        let library = ClipLibrary.shared
        for url in urls { library.enqueueAutomaticTranscription(url) }
        let pending = UserDefaults.standard.stringArray(forKey: "pendingAutomaticTranscriptions") ?? []
        guard urls.allSatisfy({ pending.contains($0.path) }) else { fatalError("In-flight jobs were not persisted") }
        let deadline = Date().addingTimeInterval(60)
        while (!library.transcribing.isEmpty || !library.transcriptionQueue.isEmpty) && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        guard library.transcribing.isEmpty, library.transcriptionQueue.isEmpty, library.error == nil else { fatalError("Automatic transcription queue failed or timed out") }
        guard urls.allSatisfy({ TranscriptFiles.read($0) != nil }) else { fatalError("Automatic transcription did not save each sidecar") }
        guard (UserDefaults.standard.stringArray(forKey: "pendingAutomaticTranscriptions") ?? []).isEmpty else { fatalError("Completed jobs were left pending") }
        print("Automatic transcription processes and persists queued clips")

        let retryURL = directory.appendingPathComponent("retry.caf")
        try FileManager.default.copyItem(at: urls[0], to: retryURL)
        let sidecar = TranscriptFiles.url(for: retryURL)
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: false)
        let info = try retryURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let bytes = info.fileSize, let date = info.contentModificationDate else {
            fatalError("Transcript retry fixture is missing file metadata")
        }
        let copy = SavedClip(url: retryURL, date: date, bytes: Int64(bytes), duration: 1)
        Self.transcribeAndWait(library, clip: copy)
        guard library.clipErrors[retryURL] != nil, TranscriptFiles.read(retryURL) == nil,
              try AVAudioFile(forReading: retryURL).length == 16_000 else {
            fatalError("A failed transcript write affected the saved audio or was not reported")
        }
        try FileManager.default.removeItem(at: sidecar)
        Self.transcribeAndWait(library, clip: copy)
        guard library.clipErrors[retryURL] == nil, TranscriptFiles.read(retryURL) != nil else {
            fatalError("Transcript retry did not produce a valid sidecar")
        }
        print("A failed transcript write preserves playable audio and can be retried")
    }

    private static func transcribeAndWait(_ library: ClipLibrary, clip: SavedClip) {
        library.transcribe(clip, using: .apple)
        let deadline = Date().addingTimeInterval(60)
        while !library.transcribing.isEmpty && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        guard library.transcribing.isEmpty else { fatalError("Transcription retry test timed out") }
    }
}
