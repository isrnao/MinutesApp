import Testing

@testable import MinutesCore

@Suite struct SpeakerSampleTests {
    private func turn(_ start: Double, _ end: Double, _ speaker: String) -> Diarization.Turn {
        Diarization.Turn(start: start, end: end, speaker: speaker)
    }

    @Test func prefersLongestPureTurn() {
        let turns = [
            turn(0, 10, "A"),  // 長いが、B と重なる
            turn(9.8, 12, "B"),
            turn(20, 24, "A"),  // ほかの声と離れている
            turn(30, 31, "A"),  // 短すぎる
        ]
        #expect(SpeakerSample.select(label: "A", turns: turns) == turn(20, 24, "A"))
    }

    @Test func purityWindowCountsNearbyTurns() {
        // B が 0.3 秒あとに始まる区間は混ざりうるので選ばない。
        let turns = [turn(0, 3, "A"), turn(3.3, 4, "B"), turn(10, 11.6, "A")]
        #expect(SpeakerSample.select(label: "A", turns: turns) == turn(10, 11.6, "A"))
    }

    @Test func fallsBackToLongestTurnAndCapsLength() {
        let turns = [turn(0, 40, "A"), turn(5, 6, "B"), turn(50, 51, "A")]
        #expect(SpeakerSample.select(label: "A", turns: turns) == turn(0, 20, "A"))
        #expect(SpeakerSample.select(label: "C", turns: turns) == nil)
    }
}
