import Foundation

@main struct TimelineCheck {
    static func main() {
        func selection(_ seconds: Int, _ video: [Range<Double>]?, available: Double = 120) -> ReplayTimeline {
            ReplayTimeline(session: UUID(), end: 120, available: available, requested: seconds,
                           paused: false, gaps: [20..<22], video: video)
        }
        let warming = selection(30, [103.3..<120], available: 16.8)
        precondition(warming.coverageLabel == "Audio + screen", warming.coverageLabel)
        precondition(warming.summary == "16 sec audio + screen", warming.summary)
        let lagging = selection(30, [104.0..<120], available: 16.8)
        precondition(lagging.coverageLabel == "Partial screen coverage", lagging.coverageLabel)
        precondition(lagging.summary == "16 sec audio · final 15 sec on screen", lagging.summary)
        let filling = selection(30, [110..<120], available: 16)
        precondition(filling.barRange(filling.audio) == 0..<(16.0 / 30))
        precondition(filling.barRange(filling.video![0]) == (6.0 / 30)..<(16.0 / 30))
        precondition(filling.coverageLabel == "Partial screen coverage")
        let partial = selection(120, [78..<120])
        precondition(partial.summary == "2 min audio · final 42 sec on screen")
        precondition(partial.gaps == [20..<22])
        precondition(selection(120, [78..<120], available: 900).summary == partial.summary)
        let full = selection(30, [78..<100, 100..<121])
        precondition(full.barRange(full.audio) == 0..<1 && full.coverageLabel == "Audio + screen")
        precondition(full.summary == "30 sec audio + screen" && full.gaps.isEmpty)
        precondition(selection(120, [], available: 18).audio == 102..<120)
        precondition(selection(120, [102..<120], available: 18.25).audio == 101.75..<120)
        precondition(selection(120, nil).summary != selection(120, []).summary)
        precondition(selection(30, [80..<90, 120..<130]).video == [])
        precondition(selection(30, [110..<120, 90..<95, 92..<99]).video == [90..<99, 110..<120])
        print("Timeline checks passed")
    }
}
