import Foundation

@main struct TimelineCheck {
    static func main() {
        func selection(_ seconds: Int, _ video: [Range<Double>]?, available: Double = 120) -> ReplayTimeline {
            ReplayTimeline(session: UUID(), end: 120, available: available, requested: seconds,
                           paused: false, gaps: [20..<22], video: video)
        }
        let partial = selection(120, [78..<120])
        precondition(partial.summary == "2 min audio · final 42 sec on screen")
        precondition(partial.gaps == [20..<22])
        precondition(selection(120, [78..<120], available: 900).summary == partial.summary)
        let full = selection(30, [78..<100, 100..<121])
        precondition(full.summary == "30 sec audio + screen" && full.gaps.isEmpty)
        precondition(selection(120, [], available: 18).audio == 102..<120)
        precondition(selection(120, [102..<120], available: 18.25).audio == 101.75..<120)
        precondition(selection(120, nil).summary != selection(120, []).summary)
        precondition(selection(30, [80..<90, 120..<130]).video == [])
        precondition(selection(30, [110..<120, 90..<95, 92..<99]).video == [90..<99, 110..<120])
        print("Timeline checks passed")
    }
}
