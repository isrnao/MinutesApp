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
        #expect(entry.needsReading == (expected.isEmpty && !term.isEmpty && !entry.isAcronym))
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
        // 3 文字以上の略語は、1 字ずつの読みで探せるので、読みを求めない。
        #expect(!GlossaryEntry(term: "RFP").needsReading)
        #expect(GlossaryEntry(term: "AI").needsReading)
        #expect(GlossaryEntry(term: "Loom").needsReading)
        #expect(GlossaryEntry(term: "AI").spelledReading == nil)
    }

    /// 英字だけの表記の聞き違い。補足は、読み、意味の順に書く。VQJ と Whiz は架空の名前。
    private let latin = [
        GlossaryEntry(term: "VQJ", note: "ブイキュージェー、ブイキュージェイ、ヴイキュージェイ。架空の部署"),
        GlossaryEntry(term: "Whiz", note: "ウィズ、ウイズ。架空の予約サービス"),
        GlossaryEntry(term: "PMO", note: "ピーエムオー。プロジェクトの管理を支える組織"),
        GlossaryEntry(term: "AMS", note: "保守運用"), GlossaryEntry(term: "RFP", note: "提案依頼書"),
        GlossaryEntry(term: "EC", note: "イーシー。ネット通販"), GlossaryEntry(term: "アプリ"),
        GlossaryEntry(term: "XSS", note: "エックスエスエス。脆弱性"), GlossaryEntry(term: "DAM", note: "ダム。素材の管理"),
        GlossaryEntry(term: "1Q", note: "イチキュー、ワンキュー。第1四半期"), GlossaryEntry(term: "RAG", note: "ラグ。検索拡張生成"),
        GlossaryEntry(term: "メール"), GlossaryEntry(term: "石井", note: "いしい。営業部所属"),
    ]

    private func latinPairs(_ text: String, adding extra: [GlossaryEntry] = []) -> [String] {
        GlossaryMatcher.candidates(latin + extra, in: "[00:01] 甲: " + text).map { $0.surface + "→" + $0.entry.term }
    }

    @Test(arguments: [
        (
            "[00:12] 甲: 次の説明会は、えっと、vqgさんのpm王さんが、あの、準備しています。",
            ["vqg→VQJ", "pm王→PMO"]
        ),
        ("[00:12] 甲: えっと、vqgjさんのpmoさんが、あの、準備しています。", ["vqgj→VQJ"]),
        ("[00:20] 甲: 会場は、普段はwithで、えっと、予約しています。", ["with→Whiz"]),
        ("[00:28] 甲: その件はbmoに、別の件はdmoに相談しました。", ["bmo→PMO", "dmo→PMO"]),
    ])
    func findsMisheardLatin(line: String, expected: [String]) {
        let found = GlossaryMatcher.candidates(latin, in: line)
        #expect(found.map { $0.surface + "→" + $0.entry.term } == expected)
    }

    /// 読みを書いていない略語は、1 字ずつの読みで探す。
    @Test func acronymsWithoutReadingsAreSpelledOut() {
        #expect(latinPairs("保守はansに頼みます。") == ["ans→AMS"])
        #expect(latinPairs("アールエフピーを出します。") == ["アールエフピー→RFP"])
    }

    @Test func aliasesMatchExactlyIgnoringCase() {
        let extra = [GlossaryEntry(term: "Okta", note: "オクタ、octa、OC2。認証のサービス")]
        #expect(latinPairs("Octaとoc2で、octalとoctaviaです。", adding: extra) == ["Octa→Okta", "oc2→Okta"])
        #expect(latinPairs("octaの話です。").isEmpty)
    }

    /// よく出る英字・大文字小文字だけの違い・1 字違いの別の略語・つながった英数字の一部は候補にしない。
    @Test(arguments: [
        "api、s 3、s3、ok、ec、id、pc、url、it、ai、ui、qa、hr、ng、pm、pl、bi、dxです。",
        "aws、sql、css、csv、pdf、cms、crm、erp、sap、sms、kpi、vpn、dns、ssl、gcp、llm、html、saasです。",
        "app、mail、site、test、team、teams、slack、box、zoom、github、web、data、this、that、come、weekです。",
        "amsとwhizとvqjとpmoとxssとdamとragと1qの話です。", "AMSさん、Whizさん、ec側、whizの画面です。",
        "vqg2とvqg-01とx_vqgです。", "石井さんに送ります。",
    ])
    func leavesCommonLatinWords(text: String) {
        #expect(latinPairs(text) == [])
    }

    @Test(arguments: [
        ("ルーム、ルウム、room。動画の共有", ["ルーム", "ルウム"], ["room"]),
        ("ルーム、room、ルウム。共有", ["ルーム", "ルウム"], ["room"]),
        ("ルーム、URL、共有のサービス", ["ルーム"], []), ("ルーム room。共有", ["ルーム"], []),
        ("room。共有", [], []), ("Video の共有。", [], []),
    ])
    func readsAliasesOnlyFromTheReadingList(note: String, readings: [String], aliases: [String]) {
        let entry = GlossaryEntry(term: "Loom", note: note)
        #expect(entry.readings == readings)
        #expect(entry.aliases == aliases)
    }
}
