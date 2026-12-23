import Foundation
import Testing

@testable import MinutesCore

@Suite struct MentionedNamesTests {
    private func names(_ texts: String...) -> [String] {
        NameSuggestions.mentionedNames(in: texts.map { TranscriptSegment(start: 0, end: 1, text: $0) })
    }

    @Test func ordersByCountThenFirstAppearance() {
        #expect(names("田中さん、佐藤さん、山本さん", "佐藤さんどうですか") == ["佐藤", "田中", "山本"])
    }

    @Test(arguments: [
        ("佐々木さんお願いします", ["佐々木"]),
        ("情報システムの山本さん", ["山本"]),
        ("スミスさんに聞きます", ["スミス"]),
        ("皆さん、お客さんと業者さん", []),
        ("メーカーさんと情シスさん", []),
        ("資料がたくさんあります", []),
        ("営業部田中さん", []),
        ("えっとアさん", []),
        ("さんはい", []),
        ("", []),
    ])
    func picksOnlyNames(_ text: String, _ expected: [String]) {
        #expect(names(text) == expected)
    }
}

@Suite struct NameCandidatesTests {
    private func candidate(_ name: String, _ distance: Float) -> VoiceMatcher.Candidate {
        .init(name: name, sample: distance, centroid: nil)
    }

    private func request(_ matches: [String: VoiceMatcher.Match]) -> NamingRequest {
        NamingRequest(jobID: UUID(), labels: matches.keys.sorted(), matches: matches, speakingTimes: [:])
    }

    @Test func listsVoicesBeforeMentionedNamesOnlyForUnmatchedLabels() {
        let request = request([
            "R_SPEAKER_0": .init(assignedName: "佐藤", topCandidates: [candidate("佐藤", 0.1)], isMatched: true),
            "R_SPEAKER_1": .init(
                assignedName: "R_SPEAKER_1", topCandidates: [candidate("森", 0.3), candidate("林", 0.5)],
                isMatched: false),
        ])
        let result = NameSuggestions.candidates(for: request, mentioned: ["林", "原"], known: [])
        #expect(result == ["R_SPEAKER_1": ["森", "林", "原"]])
    }

    /// ほかの話者に当てた名前も、1 人が 2 人に分かれたときのために残す。
    @Test func movesNamesAssignedToOthersToTheEnd() {
        let request = request([
            "SPEAKER_0": .init(assignedName: "佐藤", topCandidates: [], isMatched: true),
            "SPEAKER_1": .init(assignedName: "SPEAKER_1", topCandidates: [candidate("佐藤", 0.4)], isMatched: false),
        ])
        #expect(
            NameSuggestions.candidates(for: request, mentioned: ["原", "佐藤"], known: [])["SPEAKER_1"] == ["原", "佐藤"])
    }

    @Test func dropsIncomparableVoices() {
        let request = request([
            "SPEAKER_0": .init(
                assignedName: "SPEAKER_0", topCandidates: [candidate("田中 太郎", 0.35), candidate("古い声", 2)],
                isMatched: false)
        ])
        let result = NameSuggestions.candidates(for: request, mentioned: ["田中", "原"], known: [])
        #expect(result["SPEAKER_0"] == ["田中 太郎", "原"])
    }

    private static let familyNames: [(called: String, known: [String], expected: [String])] = [
        ("佐藤", ["佐藤 花子"], ["佐藤 花子"]),
        ("佐藤", ["佐藤　花子", "佐藤次郎"], ["佐藤　花子", "佐藤次郎"]),
        ("佐藤", ["佐藤", "佐藤 花子"], ["佐藤"]),
        ("森", ["森 一郎"], ["森 一郎"]),
        ("森", ["森田", "森田太郎"], ["森"]),
        ("小川", ["小川原"], ["小川"]),
        ("佐藤", ["田中"], ["佐藤"]),
    ]

    /// 同じ人を別の名前で覚えないよう、呼ばれた名字は、覚えている名前に置き換える。
    @Test(arguments: familyNames)
    func replacesFamilyNamesWithKnownNames(_ called: String, _ known: [String], _ expected: [String]) {
        let request = request([
            "SPEAKER_0": .init(assignedName: "SPEAKER_0", topCandidates: [], isMatched: false)
        ])
        let result = NameSuggestions.candidates(for: request, mentioned: [called], known: known)
        #expect(result["SPEAKER_0"] == expected)
    }

    @Test func limitsMentionedNames() {
        let request = request([
            "SPEAKER_0": .init(assignedName: "SPEAKER_0", topCandidates: [], isMatched: false)
        ])
        let mentioned = ["林", "森", "原", "小川", "石井", "木村", "高橋"]
        let result = NameSuggestions.candidates(for: request, mentioned: mentioned, known: [])
        #expect(result["SPEAKER_0"] == Array(mentioned.prefix(Tuning.maxMentionedNames)))
    }

    /// 覚えた声も呼ばれた名前も無ければ、候補は空（画面は入力の欄だけになる）。
    @Test func emptyWhenNothingIsKnown() {
        let request = request([
            "SPEAKER_0": .init(assignedName: "SPEAKER_0", topCandidates: [], isMatched: false)
        ])
        #expect(NameSuggestions.candidates(for: request, mentioned: [], known: []) == ["SPEAKER_0": []])
    }

    @Test func selectableNamesAreRecentFirstWithoutSyntheticVoices() {
        let old = Date(timeIntervalSinceReferenceDate: 1)
        let recent = Date(timeIntervalSinceReferenceDate: 2)
        let stored = [
            KnownVoice(name: "森", embeddings: []),
            KnownVoice(name: "林", embeddings: [], lastUsed: old),
            KnownVoice(name: "原", embeddings: [], lastUsed: recent),
            KnownVoice(name: "試験", embeddings: [], lastUsed: recent, isSynthetic: true),
        ]
        #expect(stored.selectableNames == ["原", "林", "森"])
    }
}
