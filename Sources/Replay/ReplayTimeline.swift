import Foundation

func timeLabel(_ seconds: Int) -> String {
    if seconds < 60 { return "\(seconds) sec" }
    if seconds % 60 == 0 { return "\(seconds / 60) min" }
    return "\(seconds / 60)m \(seconds % 60)s"
}

/// Half-open ranges in host-clock seconds. nil means coverage is still unknown.
struct ReplayTimeline {
    let session: UUID
    let end: Double
    let available: Double
    let requested: Int
    let paused: Bool
    let audio: Range<Double>
    let gaps: [Range<Double>]
    let video: [Range<Double>]?

    init(session: UUID, end: Double, available: Double, requested: Int, paused: Bool,
         gaps: [Range<Double>], video: [Range<Double>]?) {
        self.session = session
        self.end = end
        self.available = available
        self.requested = requested
        self.paused = paused
        let range = (end - min(available, Double(requested)))..<end
        audio = range
        func intersect(_ intervals: [Range<Double>]) -> [Range<Double>] {
            var result: [Range<Double>] = []
            for interval in intervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                let part = interval.clamped(to: range)
                guard !part.isEmpty else { continue }
                if let last = result.last, last.upperBound >= part.lowerBound {
                    result[result.count - 1] = last.lowerBound..<max(last.upperBound, part.upperBound)
                } else { result.append(part) }
            }
            return result
        }
        self.gaps = intersect(gaps)
        self.video = video.map(intersect)
    }

    func barRange(_ interval: Range<Double>) -> Range<Double> {
        let part = interval.clamped(to: audio)
        let scale = Double(max(1, requested))
        return ((part.lowerBound - audio.lowerBound) / scale)..<((part.upperBound - audio.lowerBound) / scale)
    }

    private var hasFullVideo: Bool {
        guard let video, video.count == 1, let span = video.first else { return false }
        let audioLength = audio.upperBound - audio.lowerBound
        let missing = audioLength - (span.upperBound - span.lowerBound)
        return missing <= 0.001 || (missing < 0.5 && missing < audioLength * 0.1)
    }

    var coverageLabel: String {
        guard let video else { return "Checking screen…" }
        guard !video.isEmpty else { return "Audio only" }
        if hasFullVideo { return "Audio + screen" }
        return "Partial screen coverage"
    }

    var summary: String {
        let seconds = Int(min(available, Double(requested)))
        let label = timeLabel(seconds) + " audio"
        guard let video else { return label + " · checking screen…" }
        guard !video.isEmpty else { return label + " only" }
        if hasFullVideo { return label + " + screen" }
        let duration = video.reduce(0.0) { $0 + ($1.upperBound - $1.lowerBound) }
        let length: String
        if duration < 0.5 || seconds == 0 {
            length = "<1 sec"
        } else {
            let videoSeconds = min(seconds > 1 ? seconds - 1 : seconds, Int(duration.rounded()))
            length = timeLabel(videoSeconds)
        }
        let final = video.count == 1 && video.first?.upperBound == end ? "final " : ""
        return label + " · " + final + length + " on screen"
    }
}
