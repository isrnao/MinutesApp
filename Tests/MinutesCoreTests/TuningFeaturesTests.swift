import Foundation
import Testing

@testable import MinutesCore

@Suite struct JoiningAndExclusionTests {
    @Test(arguments: [
        ("始めます。", "今日は", "始めます。今日は"),
        ("ス", "ポット", "スポット"),
        ("Claude", "Code", "Claude Code"),
        ("AI", "枠", "AI枠"),
        ("", "x", "x"),
    ])
    func joinsJapaneseWithoutSpaces(_ first: String, _ second: String, _ expected: String) {
        #expect(SpeakerAssigner.joined(first, second) == expected)
    }

    @Test func excludedSpeakerLinesAreDroppedBeforeMerging() {
        // 相手側の話の途中に、マイク側のまわりの声が割り込む。外すと、相手側の 2 行が 1 行にまとまる。
        let segments = SpeakerAssigner.mergeTracks(
            remote: [
                TranscriptSegment(start: 0, end: 2, text: "前半"), TranscriptSegment(start: 2.5, end: 4, text: "後半"),
            ],
            local: [TranscriptSegment(start: 2.1, end: 2.4, text: "まわりの声")],
            micDelay: 0, micLabel: "Me")
        let topology = SpeakerAssigner.Topology.dualTrack(
            remote: Diarization(turns: [.init(start: 0, end: 4, speaker: "SPEAKER_0")]),
            local: Diarization(turns: [.init(start: 2, end: 3, speaker: "SPEAKER_0")]))
        let names = ["R_SPEAKER_0": "宮崎", "M_SPEAKER_0": "M_SPEAKER_0"]
        let kept = SpeakerAssigner.label(segments, topology: topology, names: names, micLabel: "Me")
        #expect(kept.map(\.formattedLine) == ["[00:00] 宮崎: 前半", "[00:02] M_SPEAKER_0: まわりの声", "[00:02] 宮崎: 後半"])
        let dropped = SpeakerAssigner.label(
            segments, topology: topology, names: names, micLabel: "Me", excluded: ["M_SPEAKER_0"])
        #expect(dropped.map(\.formattedLine) == ["[00:00] 宮崎: 前半後半"])
    }

    @Test func oldSavedDecisionsStillDecode() throws {
        let decision = try JSONDecoder().decode(
            NamingDecision.self, from: Data(#"{"names":{"A":"x"},"confirmedByUser":true}"#.utf8))
        #expect(decision.excluded.isEmpty)
        let request = try JSONDecoder().decode(
            NamingRequest.self,
            from: Data(
                #"{"jobID":"A83B3AFE-1234-4321-ABCD-0123456789AB","labels":[],"matches":{},"speakingTimes":{}}"#.utf8))
        #expect(request.suggestedExclusions.isEmpty)
    }
}
