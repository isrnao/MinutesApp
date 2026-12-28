import Testing

@testable import MinutesCore

@Suite struct GlossarySuggestionTests {
    @Test func notesRespectReadingSyntax() {
        #expect(GlossarySuggestion.note(from: " ポップ。店頭の販促物。\n") == "ポップ。店頭の販促物")
        #expect(GlossarySuggestion.note(from: "ピーオーシー、ポック。概念実証") == "ピーオーシー、ポック。概念実証")
        #expect(GlossarySuggestion.note(from: "アオゾラ。要確認") == "アオゾラ")
        #expect(GlossarySuggestion.note(from: "ハンソクブツ、販促物。販売促進のための物", term: "販促物") == "ハンソクブツ。販売促進のための物")
        #expect(GlossarySuggestion.note(from: "販促物。意味", term: "販促物") == nil)
        for invalid in ["", "要確認。組織", "POP。意味", "ポップ。説明\n余計な行", "ポップ。説明。別の文", "ポップ、。販促物"] {
            #expect(GlossarySuggestion.note(from: invalid) == nil)
        }
    }

    @Test func minimalContext() {
        let request = GlossarySuggestion(
            term: " POP ", before: "外側" + String(repeating: "あ", count: 100),
            after: String(repeating: "い", count: 100) + "外側", original: "トップ")
        #expect(!request.prompt.user.contains("外側"))
        #expect(request.prompt.user.contains("【POP】"))
        #expect(GlossarySuggestion(term: "Loom").prompt.user == "用語 Loom")
    }
}
