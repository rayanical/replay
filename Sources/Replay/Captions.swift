import Foundation
import Darwin

struct ScreenCaptionTiming: Codable {
    let version: Int
    /// Seconds between the start of the original audio clip and the screen video.
    let audioOffset: Double
    let duration: Double
}

enum CaptionFiles {
    private struct Event { let time: Double; let index: Int; let starts: Bool }
    private struct Cue { var start: Double; var end: Double; let text: String }
    static func timingURL(for clip: URL) -> URL { clip.appendingPathExtension("screen.json") }
    /// The same basename as `<clip>.m4a.mov`, so VLC can autodetect it.
    static func subtitleURL(for clip: URL) -> URL { clip.appendingPathExtension("srt") }
    static func readTiming(for clip: URL) -> ScreenCaptionTiming? {
        guard let data = try? Data(contentsOf: timingURL(for: clip)), let timing = try? JSONDecoder().decode(ScreenCaptionTiming.self, from: data),
              timing.version == 1, timing.audioOffset.isFinite, timing.audioOffset >= 0, timing.audioOffset <= 3700, timing.duration.isFinite, timing.duration > 0, timing.duration <= 3700 else { return nil }
        return timing
    }
    static func writeTiming(_ timing: ScreenCaptionTiming, for clip: URL) throws {
        guard timing.version == 1, timing.audioOffset.isFinite, timing.audioOffset >= 0, timing.audioOffset <= 3700, timing.duration.isFinite, timing.duration > 0, timing.duration <= 3700 else { throw ReplayError.message("Invalid screen caption timing.") }
        try writePrivately(JSONEncoder().encode(timing), to: timingURL(for: clip))
    }
    /// Writes captions only when the exact video-to-audio alignment is known.
    @discardableResult static func synchronize(for clip: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: clip.appendingPathExtension("mov").path), let timing = readTiming(for: clip), let document = TranscriptFiles.read(clip) else { return false }
        try writePrivately(Data(render(document, timing: timing).utf8), to: subtitleURL(for: clip))
        return true
    }
    private static func phrases(_ segment: TranscriptSegment) -> [TimedText] {
        guard let timings = segment.timings else {
            return [TimedText(start: segment.start, end: segment.end, text: segment.text)]
        }
        var result = [TimedText]()
        var text = ""
        var start = 0.0, end = 0.0
        func flush() {
            if !text.isEmpty { result.append(TimedText(start: start, end: end, text: text)) }
            text = ""
        }
        for part in timings where part.start.isFinite && part.end.isFinite && part.end > part.start {
            if !text.isEmpty && (part.start - end >= 0.55 || part.end - start > 4 || text.count + part.text.count > 72) { flush() }
            if text.isEmpty { start = part.start }
            text += part.text
            end = part.end
            if let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last, ".?!".contains(last) { flush() }
        }
        flush()
        return result
    }
    static func render(_ document: TranscriptDocument, timing: ScreenCaptionTiming) -> String {
        guard timing.audioOffset.isFinite, timing.audioOffset >= 0, timing.audioOffset <= 3700, timing.duration.isFinite, timing.duration > 0, timing.duration <= 3700 else { return "" }
        var texts = [String](), events = [Event]()
        for segment in document.segments {
            for phrase in phrases(segment) {
                guard phrase.start.isFinite, phrase.end.isFinite else { continue }
                let start = max(0, phrase.start - timing.audioOffset), end = min(timing.duration, phrase.end - timing.audioOffset)
                guard end > start else { continue }
                let content = phrase.text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
                guard !content.isEmpty else { continue }
                let prefix: String
                switch segment.source { case "Microphone": prefix = "Mic: "; case "Computer audio": prefix = "Computer: "; default: prefix = "" }
                let index = texts.count; texts.append(prefix + content)
                events.append(Event(time: start, index: index, starts: true)); events.append(Event(time: end, index: index, starts: false))
            }
        }
        events.sort { $0.time < $1.time }
        var active = Set<Int>(), cues = [Cue](), i = 0
        while i < events.count {
            let time = events[i].time
            while i < events.count && events[i].time == time { if events[i].starts { active.insert(events[i].index) } else { active.remove(events[i].index) }; i += 1 }
            guard i < events.count, events[i].time > time, !active.isEmpty else { continue }
            let text = active.sorted().map { texts[$0] }.joined(separator: "\n")
            let end = events[i].time
            if let last = cues.last, last.text == text, abs(last.end - time) < 0.000001 { cues[cues.count - 1].end = end }
            else { cues.append(Cue(start: time, end: end, text: text)) }
        }
        func stamp(_ seconds: Double) -> String {
            let ms = Int64((seconds * 1000).rounded()); let total = max(Int64(0), ms)
            return String(format: "%02lld:%02lld:%02lld,%03lld", total / 3_600_000, (total / 60_000) % 60, (total / 1000) % 60, total % 1000)
        }
        return cues.filter { ($0.end * 1000).rounded() > ($0.start * 1000).rounded() }.enumerated().map { index, cue in
            "\(index + 1)\n\(stamp(cue.start)) --> \(stamp(cue.end))\n\(cue.text)\n"
        }.joined(separator: "\n")
    }
    private static func writePrivately(_ data: Data, to destination: URL) throws {
        let fm = FileManager.default
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".timefold-captions-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let temp = staging.appendingPathComponent("file")
        guard fm.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw ReplayError.message("Could not create captions.") }
        try data.write(to: temp)
        guard Darwin.rename(temp.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
