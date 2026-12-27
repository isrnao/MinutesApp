import Testing

@testable import MinutesCore

@Suite struct TranscriptionHintsTests {
    @Test func termsAreCleanedAndLimited() {
        let terms = [" VQJ\n", "VQJ", "", "  ", "会", "備品\n選考会", "A\tB", "A=B", "営業・企画", "備品選考会"]
        #expect(
            GlossaryEntry.transcriptionHints(terms.map { GlossaryEntry(term: $0, note: "補足") })
                == ["VQJ", "営業・企画", "備品選考会"])
        let many = (0..<(Tuning.transcriptionHintLimit + 5)).map { GlossaryEntry(term: "用語\($0)") }
        #expect(GlossaryEntry.transcriptionHints(many) == many.prefix(Tuning.transcriptionHintLimit).map(\.term))
        #expect(GlossaryEntry.transcriptionHints([]).isEmpty)
    }

    /// 1 文字 1 語で、時刻は文字の位置。
    private func words(_ text: String) -> [WordTiming] {
        text.enumerated().map { WordTiming(word: String($1), start: Double($0), end: Double($0) + 1) }
    }

    /// 用語に当たる所だけを写し、離れた所の違いは採らない。
    @Test(arguments: [
        ("えっと、vqgjさんのpmoさんが", "えっと、VQJさんのPMOさんが", "えっと、VQJさんのPMOさんが"),
        ("あの、備品先行会のところで", "あの、備品選考会のところで", "あの、備品選考会のところで"),
        ("体験版廃のご案内資料の準備", "体験版配布の準備", "体験版配布のご案内資料の準備"),
        ("水曜日に実施します", "3Qに実施", "水曜日に実施します"),
        ("備品の選考会です", "備品選考会です", "備品選考会です"),
        ("の会", "VQJの会", "VQJの会"),
        ("反則ものの定例です", "販促物の定例です", "販促物の定例です"),
        ("反則ものの、のの字", "販促物の、の字", "販促物の、のの字"),
        ("変わらない文", "変わらない文", "変わらない文"),
        ("本文", "", "本文"),
    ])
    func onlyChangesTouchingTermsAreTaken(base: String, hinted: String, expected: String) {
        let original = words(base)
        let result = TranscriptionHints.apply(["VQJ", "PMO", "備品選考会", "体験版配布", "販促物"], from: hinted, to: original)
        #expect(result.map(\.word).joined() == expected)
        #expect(result.map(\.start) == original.map(\.start))
        #expect(result.map(\.end) == original.map(\.end))
    }

    /// 用語集の「高橋」が「高梨さん」を「高橋さん」に変えないよう、敬称の付いた名前への書き換えは採らない。
    @Test(arguments: [
        ("高梨さん、お願いします", "高橋さん、お願いします", "高梨さん、お願いします"),
        ("高梨様に確認します", "高橋様に確認します", "高梨様に確認します"),
        ("高端製作所の件です", "高橋製作所の件です", "高橋製作所の件です"),
        ("vqgさんの会議", "VQJさんの会議", "VQJさんの会議"),
    ])
    func namesWithHonorificsAreNotRewritten(base: String, hinted: String, expected: String) {
        let result = TranscriptionHints.apply(["高橋", "VQJ"], from: hinted, to: words(base))
        #expect(result.map(\.word).joined() == expected)
    }

    @Test func replacedWordsKeepTheirLineAndTime() {
        let original = [
            WordTiming(word: "", start: 0, end: 0.1), WordTiming(word: "vq", start: 0.1, end: 0.3),
            WordTiming(word: "gjさん", start: 0.3, end: 0.8), WordTiming(word: "。", start: 0.8, end: 0.8),
            WordTiming(word: "はい", start: 2, end: 2.4),
        ]
        let result = TranscriptionHints.apply(["VQJ"], from: "VQJさん。はい", to: original)
        #expect(result.map(\.word) == ["", "VQJ", "さん", "。", "はい"])
        let lines = SegmentBuilder.segments(
            text: result.map(\.word).joined(), words: result, audioDuration: 3)
        #expect(lines.map(\.text) == ["VQJさん。", "はい"])
        #expect(lines.map(\.start) == [0, 2])
        #expect(TranscriptionHints.apply(["VQJ"], from: "VQJ", to: []).isEmpty)
    }
}
