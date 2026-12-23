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
            micLabel: "Me"
        )
        #expect(merged.map(\.text) == ["r1", "m1", "m2", "r2"])
        #expect(merged.map(\.speaker) == ["Remote", "Me", "Me", "Remote"])
        #expect(merged[1].start == 1.5)
    }

    @Test func mergeTracksKeepsRemoteFirstOnSameStart() {
        let merged = SpeakerAssigner.mergeTracks(
            remote: [line(2, 3, "r")], local: [line(2, 3, "m")], micDelay: 0, micLabel: "Me")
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
            [line(7, 8, "x"), line(9, 10, "y", "Remote")], diarization: Diarization(turns: []), names: [:])
        // 区間が無ければ、行に話者があればそのまま、無ければ UNKNOWN。
        #expect(empty.map(\.speaker) == ["UNKNOWN", "Remote"])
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
            remote: [line(0, 1, "相手")], local: [line(2, 3, "自分")], micDelay: 0, micLabel: "Me")
        let result = SpeakerAssigner.label(
            lines,
            topology: .dualTrack(
                remote: Diarization(turns: [turn(0, 1, "SPEAKER_0")]),
                local: Diarization(turns: [turn(2, 3, "SPEAKER_0")])
            ),
            names: ["R_SPEAKER_0": "田中", "M_SPEAKER_0": "M_SPEAKER_0"],
            micLabel: "Me"
        )
        #expect(result.map(\.speaker) == ["田中", "M_SPEAKER_0"])
    }

    @Test func identicalDisplayNamesKeepTrackAcrossSaveAndExclusion() throws {
        let lines = SpeakerAssigner.mergeTracks(
            remote: [line(0, 1, "相手")], local: [line(2, 3, "自分")], micDelay: 0, micLabel: "Remote")
        let restored = try JSONDecoder().decode([TranscriptSegment].self, from: JSONEncoder().encode(lines))
        let side = Diarization(turns: [turn(0, 3, "S")])
        let topology = SpeakerAssigner.Topology.dualTrack(remote: side, local: side)
        let named = SpeakerAssigner.label(
            restored, topology: topology, names: ["R_S": "甲", "M_S": "乙"], micLabel: "Remote")
        #expect(named.map(\.speaker) == ["甲", "乙"])
        let filtered = SpeakerAssigner.label(
            restored, topology: topology, names: [:], micLabel: "Remote", excluded: ["M_S"])
        #expect(filtered.map(\.text) == ["相手"])
        let old = try JSONDecoder().decode(
            TranscriptSegment.self, from: Data(#"{"start":0,"end":1,"speaker":"Me","text":"自分"}"#.utf8))
        #expect(
            SpeakerAssigner.label([old], topology: topology, names: ["M_S": "乙"], micLabel: "Me").first?.speaker == "乙")
    }

    @Test func labelRemoteOnlyKeepsMicLines() {
        let lines = SpeakerAssigner.mergeTracks(
            remote: [line(0, 1, "相手")], local: [line(5, 6, "自分")], micDelay: 0, micLabel: "Me")
        let result = SpeakerAssigner.label(
            lines,
            topology: .remoteOnly(Diarization(turns: [turn(0, 1, "SPEAKER_0")])),
            names: ["SPEAKER_0": "田中"],
            micLabel: "Me"
        )
        #expect(result.map(\.speaker) == ["田中", "Me"])
    }

    @Test func labelSingleMergesConsecutiveLines() {
        let result = SpeakerAssigner.label(
            [line(0, 1, "一"), line(1.2, 2, "二"), line(2.5, 3, "三")],
            topology: .single(Diarization(turns: [turn(0, 2.2, "SPEAKER_0"), turn(2.2, 3, "SPEAKER_1")])),
            names: [:],
            micLabel: "Me"
        )
        #expect(result.map(\.formattedLine) == ["[00:00] SPEAKER_0: 一二", "[00:02] SPEAKER_1: 三"])
    }

    @Test func mergingTracksPrefixesLabels() {
        let merged = Diarization.mergingTracks(
            remote: Diarization(
                turns: [turn(1, 2, "SPEAKER_0")], speakingTimes: ["SPEAKER_0": 1], embeddings: ["SPEAKER_0": [1]]),
            local: Diarization(
                turns: [turn(0, 1, "SPEAKER_0")], speakingTimes: ["SPEAKER_0": 1], embeddings: ["SPEAKER_0": [2]])
        )
        #expect(merged.turns.map(\.speaker) == ["M_SPEAKER_0", "R_SPEAKER_0"])
        #expect(Set(merged.speakingTimes.keys) == ["R_SPEAKER_0", "M_SPEAKER_0"])
        #expect(merged.embeddings["M_SPEAKER_0"] == [2])
    }

    @Test(arguments: [
        ("R_SPEAKER_3", SpeakerKey.Side.remote, "SPEAKER_3"),
        ("M_SPEAKER_0", SpeakerKey.Side.local, "SPEAKER_0"),
        ("SPEAKER_1", SpeakerKey.Side.single, "SPEAKER_1"),
    ])
    func speakerKeyRoundTrip(_ encoded: String, _ side: SpeakerKey.Side, _ id: String) {
        let key = SpeakerKey(encoded: encoded)
        #expect(key.side == side)
        #expect(key.id == id)
        #expect(key.encoded == encoded)
    }
}
