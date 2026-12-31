import Foundation
import Testing

@testable import MinutesCore

@Suite struct SpeakerAssignerTests {
    private func line(_ start: Double, _ end: Double, _ text: String, _ speaker: String = "") -> TranscriptSegment {
        TranscriptSegment(start: start, end: end, text: text, speaker: speaker)
    }

    private func turn(_ start: Double, _ end: Double, _ speaker: String) -> Diarization.Turn {
        Diarization.Turn(start: start, end: end, speaker: speaker)
    }

    @Test func mergeTracksLabelsShiftsAndSorts() {
        let merged = SpeakerAssigner.mergeTracks(
            remote: [line(1, 2, "r1"), line(5, 6, "r2")],
            local: [line(0, 1, "m1"), line(3, 4, "m2")],
            micDelay: 1.5,
            micLabel: "自分"
        )
        #expect(merged.map(\.text) == ["r1", "m1", "m2", "r2"])
        #expect(merged.map(\.speaker) == ["相手側", "自分", "自分", "相手側"])
        #expect(merged[1].start == 1.5)
    }

    @Test func mergeTracksKeepsRemoteFirstOnSameStart() {
        let merged = SpeakerAssigner.mergeTracks(
            remote: [line(2, 3, "r")], local: [line(2, 3, "m")], micDelay: 0, micLabel: "自分")
        #expect(merged.map(\.text) == ["r", "m"])
    }

    @Test func assignPicksLongestOverlapAndEarlierOnTie() {
        let diarization = Diarization(turns: [turn(0, 2, "A"), turn(2, 4, "B"), turn(4, 6, "C")])
        let result = SpeakerAssigner.assign(
            [line(1, 3.5, "x"), line(1, 3, "tie")], diarization: diarization, names: ["B": "佐藤"])
        #expect(result.map(\.speaker) == ["佐藤", "A"])
    }

    @Test func assignFallsBackToNearestTurnThenUnknown() {
        let diarization = Diarization(turns: [turn(0, 1, "A"), turn(10, 11, "B")])
        let result = SpeakerAssigner.assign([line(7, 8, "x")], diarization: diarization, names: [:])
        #expect(result.map(\.speaker) == ["B"])
        let empty = SpeakerAssigner.assign(
            [line(7, 8, "x"), line(9, 10, "y", "相手側")], diarization: Diarization(turns: []), names: [:])
        // 区間が無ければ、行に話者があればそのまま、無ければ 話者不明。
        #expect(empty.map(\.speaker) == ["話者不明", "相手側"])
    }

    @Test func overlappingTurnsAndNearestTiesMatchFullScan() {
        let turns = [turn(0, 8, "A"), turn(1, 2, "B"), turn(4, 8, "C"), turn(10, 12, "D")]
        let lines = [line(5, 6, "a"), line(8, 8, "b"), line(9, 9, "c"), line(9.1, 9.5, "d"), line(20, 21, "e")]
        for input in [turns, [turns[0], turns[3], turns[1], turns[2]]] {
            let result = SpeakerAssigner.assign(lines, diarization: Diarization(turns: input), names: [:])
            #expect(result.map(\.speaker) == ["A", "A", "A", "D", "D"])
        }
    }

    @Test func mergeConsecutiveJoinsSameSpeakerWithinGap() {
        let merged = SpeakerAssigner.mergeConsecutive([
            line(0, 1, "a", "S"), line(3, 4, "b", "S"),  // 間 2.0 秒: つなぐ
            line(6.01, 7, "c", "S"),  // 間 2.01 秒: つながない
            line(7, 8, "d", "T"),
        ])
        #expect(merged.map(\.text) == ["a b", "c", "d"])
        #expect(merged.first?.end == 4)
    }

    @Test func labelDualTrackUsesPrefixedNamesPerSide() {
        let lines = SpeakerAssigner.mergeTracks(
            remote: [line(0, 1, "相手")], local: [line(2, 3, "自分")], micDelay: 0, micLabel: "自分")
        let result = SpeakerAssigner.label(
            lines,
            topology: .bothSides(
                remote: Diarization(turns: [turn(0, 1, "話者1")]),
                local: Diarization(turns: [turn(2, 3, "話者1")])
            ),
            names: ["相手側の話者1": "田中", "マイク側の話者1": "マイク側の話者1"],
            micLabel: "自分"
        )
        #expect(result.map(\.speaker) == ["田中", "マイク側の話者1"])
    }

    @Test func identicalDisplayNamesKeepTrackAcrossSaveAndExclusion() throws {
        let lines = SpeakerAssigner.mergeTracks(
            remote: [line(0, 1, "相手")], local: [line(2, 3, "自分")], micDelay: 0, micLabel: "Remote")
        let restored = try JSONDecoder().decode([TranscriptSegment].self, from: JSONEncoder().encode(lines))
        let side = Diarization(turns: [turn(0, 3, "S")])
        let topology = SpeakerAssigner.Topology.bothSides(remote: side, local: side)
        let named = SpeakerAssigner.label(
            restored, topology: topology, names: ["相手側のS": "甲", "マイク側のS": "乙"], micLabel: "Remote")
        #expect(named.map(\.speaker) == ["甲", "乙"])
        let filtered = SpeakerAssigner.label(
            restored, topology: topology, names: [:], micLabel: "Remote", excluded: ["マイク側のS"])
        #expect(filtered.map(\.text) == ["相手"])
        let old = try JSONDecoder().decode(
            TranscriptSegment.self, from: Data(#"{"start":0,"end":1,"speaker":"Me","text":"自分"}"#.utf8))
        #expect(
            SpeakerAssigner.label([old], topology: topology, names: ["マイク側のS": "乙"], micLabel: "自分").first?.speaker
                == "乙")
    }

    @Test func labelRemoteOnlyKeepsMicLines() {
        let lines = SpeakerAssigner.mergeTracks(
            remote: [line(0, 1, "相手")], local: [line(5, 6, "自分")], micDelay: 0, micLabel: "自分")
        let result = SpeakerAssigner.label(
            lines,
            topology: .remoteOnly(Diarization(turns: [turn(0, 1, "話者1")])),
            names: ["相手側の話者1": "田中"],
            micLabel: "自分"
        )
        #expect(result.map(\.speaker) == ["田中", "自分"])
        // 保存済みの前置きなしキーでも、相手側の話者として名前を付ける。
        let saved = SpeakerAssigner.label(
            lines,
            topology: .remoteOnly(Diarization(turns: [turn(0, 1, "話者1")])),
            names: ["話者1": "田中"],
            micLabel: "自分"
        )
        #expect(saved.map(\.speaker) == ["田中", "自分"])
        let excluded = SpeakerAssigner.label(
            lines,
            topology: .remoteOnly(Diarization(turns: [turn(0, 1, "話者1")])),
            names: ["相手側の話者1": "相手側の話者1"],
            micLabel: "自分",
            excluded: ["相手側の話者1"]
        )
        #expect(excluded.map(\.text) == ["自分"])
    }

    @Test func labelLocalOnlyUsesPrefixedMicrophoneNames() {
        let lines = SpeakerAssigner.mergeTracks(
            remote: [line(0, 1, "相手")], local: [line(5, 6, "自分")], micDelay: 0, micLabel: "自分")
        let named = SpeakerAssigner.label(
            lines,
            topology: .localOnly(Diarization(turns: [turn(5, 6, "話者1")])),
            names: ["マイク側の話者1": "佐藤"],
            micLabel: "自分"
        )
        #expect(named.map(\.speaker) == ["相手側", "佐藤"])
        let excluded = SpeakerAssigner.label(
            lines,
            topology: .localOnly(Diarization(turns: [turn(5, 6, "話者1")])),
            names: [:],
            micLabel: "自分",
            excluded: ["マイク側の話者1"]
        )
        #expect(excluded.map(\.text) == ["相手"])
    }

    @Test func labelSingleMergesConsecutiveLines() {
        let result = SpeakerAssigner.label(
            [line(0, 1, "一"), line(1.2, 2, "二"), line(2.5, 3, "三")],
            topology: .single(Diarization(turns: [turn(0, 2.2, "話者1"), turn(2.2, 3, "話者2")])),
            names: [:],
            micLabel: "自分"
        )
        #expect(result.map(\.formattedLine) == ["[00:00] 話者1: 一二", "[00:02] 話者2: 三"])
    }

    @Test func mergingTracksPrefixesLabels() {
        let merged = Diarization.mergingTracks(
            remote: Diarization(
                turns: [turn(1, 2, "話者1")], speakingTimes: ["話者1": 1], embeddings: ["話者1": [1]]),
            local: Diarization(
                turns: [turn(0, 1, "話者1")], speakingTimes: ["話者1": 1], embeddings: ["話者1": [2]])
        )
        #expect(merged.turns.map(\.speaker) == ["マイク側の話者1", "相手側の話者1"])
        #expect(Set(merged.speakingTimes.keys) == ["相手側の話者1", "マイク側の話者1"])
        #expect(merged.embeddings["マイク側の話者1"] == [2])
    }

    @Test(arguments: [
        ("相手側の話者4", SpeakerKey.Side.remote, "話者4"),
        ("マイク側の話者1", SpeakerKey.Side.local, "話者1"),
        ("話者2", SpeakerKey.Side.single, "話者2"),
    ])
    func speakerKeyRoundTrip(_ encoded: String, _ side: SpeakerKey.Side, _ id: String) {
        let key = SpeakerKey(encoded: encoded)
        #expect(key.side == side)
        #expect(key.id == id)
        #expect(key.encoded == encoded)
    }
}
