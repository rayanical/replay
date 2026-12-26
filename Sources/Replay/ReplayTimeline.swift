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

    var summary: String {
        let label = timeLabel(Int(min(available, Double(requested)))) + " audio"
        guard let video else { return label + " · checking screen…" }
        guard !video.isEmpty else { return label + " only" }
        if video == [audio] { return label + " + screen" }
        let duration = video.reduce(0.0) { $0 + ($1.upperBound - $1.lowerBound) }
        let length = duration < 0.5 ? "<1 sec" : timeLabel(Int(duration.rounded()))
        let final = video.count == 1 && video.first?.upperBound == end ? "final " : ""
        return label + " · " + final + length + " on screen"
    }
}
