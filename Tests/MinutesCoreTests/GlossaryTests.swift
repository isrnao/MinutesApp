import Foundation
import Testing

@testable import MinutesCore

@Suite struct GlossaryTests {
    private let entries = [
        GlossaryEntry(term: "POP", note: "ポップ。店頭に設置する販促物"),
        GlossaryEntry(term: "RAG", note: "ラグ。検索拡張生成"),
        GlossaryEntry(term: "PoC", note: "ピーオーシー、ポック。概念実証"),
        GlossaryEntry(term: "規程", note: "社内ルールの文書"),
        GlossaryEntry(term: "販促物"),
        GlossaryEntry(term: "小川", note: "おがわ。総務部所属"),
        GlossaryEntry(term: "髙橋", note: "たかはし。営業部所属"),
        GlossaryEntry(term: "EC", note: "イーシー。ネット通販"),
    ]

    private func pairs(_ text: String) -> [String] {
        GlossaryMatcher.candidates(entries, in: text).map { $0.surface + "→" + $0.entry.term }
    }

    @Test(arguments: [
        ("[00:01] 甲: 店頭のトップはどうしますか。", ["トップ→POP"]),
        ("[00:01] 甲: 方式はラック、予算はドックの分です。", ["ラック→RAG", "ドック→PoC"]),
        ("[00:01] 甲: 社内規定を対象にします。", ["規定→規程"]),
        ("[00:01] 甲: 反則ものの定例です。", ["反則もの→販促物"]),
        ("[00:01] 甲: 高橋さんにお願いします。", ["高橋→髙橋"]),
    ])
    func findsSimilarSounds(text: String, expected: [String]) {
        #expect(pairs(text) == expected)
    }

    /// 複合語の一部・別人の名前・すでに正しい形・話者名は候補にしない。
    @Test(arguments: [
        "[00:01] 甲: トップページを直します。", "[00:01] 甲: 火曜は人間ドックです。", "[00:01] 甲: 小沢さんに送ります。",
        "[00:01] 甲: 石井さんに送ります。", "[00:01] 甲: POPとRAGと規程の話です。", "[00:01] トップ: はい。", "",
    ])
    func leavesOtherWords(text: String) {
        #expect(pairs(text).isEmpty)
    }

    @Test func reusedDistanceDoesNotReuseSpellingOrHonorific() {
        let text = "[00:01] 甲: トップです。トップさん、トップです。規程。規定。"
        #expect(pairs(text) == ["トップ→POP", "トップ→POP", "規定→規程"])
    }

    @Test func noCandidatesMeansNoQuestion() {
        #expect(GlossaryReview(entries: entries, transcript: "[00:01] 甲: 今日は終わりです。") == nil)
        #expect(GlossaryReview(entries: [], transcript: "[00:01] 甲: 店頭のトップです。") == nil)
    }

    @Test func appliesOnlyAcceptedAnswersAndSeparatesSameWords() throws {
        let text = "[00:01] 甲: 店頭のトップです。\n[00:02] 乙: 次のトップです。\n[00:03] 甲: 社内規定です。"
        let review = try #require(GlossaryReview(entries: entries, transcript: text))
        // 同じ語（トップ）の間に、別の語（規定）が入る。
        let user = review.prompt.user
        let first = try #require(user.range(of: "1.\nA: …"))
        let second = try #require(user.range(of: "2.\nA: …"))
        #expect(user[first.upperBound..<second.lowerBound].contains("【トップ】"))
        #expect(user[second.upperBound...].contains("【規定】"))
        #expect(!user.contains("[00:0"))

        let some = review.apply("1: B\n2: B\n3: A\n")
        #expect(some.text == "[00:01] 甲: 店頭のPOPです。\n[00:02] 乙: 次のトップです。\n[00:03] 甲: 社内規程です。")
        #expect(some.corrections.map(\.term) == ["POP", "規程"])
        for reply in ["", "すべて A です", "9: B\n0: B", "1: BC", "1: A\n1: B"] {
            let none = review.apply(reply)
            #expect(none.text == text)
            #expect(none.corrections.isEmpty)
        }
    }

    /// 上限を超えた分は、同じ語の答えがそろったときだけ同じにする。
    @Test(arguments: [true, false])
    func answersBeyondTheLimitFollowOnlyAgreement(agree: Bool) throws {
        let count = Tuning.glossaryReviewLimit + 5
        let text = (0..<count).map { "[00:\($0 + 10)] 甲: 店頭のトップです。" }.joined(separator: "\n")
        let review = try #require(GlossaryReview(entries: entries, transcript: text))
        let reply = (1...Tuning.glossaryReviewLimit).map { "\($0): \(agree || $0 > 1 ? "B" : "A")" }.joined(
            separator: "\n")
        #expect(review.apply(reply).corrections.first?.count == (agree ? count : Tuning.glossaryReviewLimit - 1))
    }

    @Test(arguments: [
        ("PoC", "ピーオーシー、ポック。概念実証", ["ピーオーシー", "ポック"]),
        ("RAG", "読み方はラグ。検索拡張生成", ["ラグ"]), ("POP", "ポップ 店頭の販促物", ["ポップ"]),
        ("規程", "社内ルールの文書", ["規程"]), ("株式会社青葉", "あおば。取引先", ["あおば"]),
        ("RFP", "提案依頼書", []), ("Figma", "", []), ("", "", []),
    ])
    func readsTheHeadOfTheNote(term: String, note: String, expected: [String]) {
        let entry = GlossaryEntry(term: term, note: note)
        #expect(entry.readings == expected)
        #expect(entry.needsReading == (expected.isEmpty && !term.isEmpty))
    }

    @Test func cleaningDropsEmptyRowsAndMergesDuplicates() {
        let cleaned = GlossaryEntry.cleaned([
            GlossaryEntry(term: " POP \n"), GlossaryEntry(term: "  ", note: "補足だけ"),
            GlossaryEntry(term: "POP", note: " ポップ。販促物 "), GlossaryEntry(term: "POP", note: "別の補足"),
        ])
        #expect(cleaned == [GlossaryEntry(term: "POP", note: "ポップ。販促物")])
    }

    /// 補足に「ピーオーシー」しか無くても、「ドック」を POP に当てない。つづりから読めない略語は推定しない。
    @Test func shortAcronymsAlsoReadAsWords() {
        let short = [GlossaryEntry(term: "POP", note: "ポップ。販促物"), GlossaryEntry(term: "PoC", note: "ピーオーシー。概念実証")]
        let found = GlossaryMatcher.candidates(short, in: "[00:01] 甲: ドックの予算と、店頭のトップです。")
        #expect(found.map(\.entry.term) == ["PoC", "POP"])
        #expect(!GlossaryEntry(term: "PoC").needsReading)
        #expect(GlossaryEntry(term: "RFP").spelledReading == nil)
        #expect(GlossaryEntry(term: "AI").spelledReading == nil)
    }
}
