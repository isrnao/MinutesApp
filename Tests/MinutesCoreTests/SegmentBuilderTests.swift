import Testing

@testable import MinutesCore

@Suite struct SegmentBuilderTests {
    private func word(_ text: String, _ start: Double, _ end: Double) -> WordTiming {
        WordTiming(word: text, start: start, end: end)
    }

    @Test func noWordsGivesOneLineOverTheWholeAudio() {
        let lines = SegmentBuilder.segments(text: "  こんにちは。 ", words: [], audioDuration: 12)
        #expect(lines == [TranscriptSegment(start: 0, end: 12, text: "こんにちは。")])
        #expect(SegmentBuilder.segments(text: "  ", words: [], audioDuration: 12).isEmpty)
    }

    @Test func splitsAfterSentenceEndAndKeepsPunctuation() {
        let lines = SegmentBuilder.segments(
            text: "はい、そうです。次に行きます！",
            words: [
                word("はい", 0.0, 0.3), word("そうです", 0.4, 0.9),
                word("次に", 1.0, 1.3), word("行きます", 1.3, 1.8),
            ],
            audioDuration: 2
        )
        #expect(lines.map(\.text) == ["はい、そうです。", "次に行きます！"])
        #expect(lines.map(\.start) == [0.0, 1.0])
        #expect(lines.map(\.end) == [0.9, 1.8])
    }

    @Test func splitsAtGapLongerThanMaxGap() {
        // 句点の無い話者の切り替わり（「…助かりますじゃあ…」）を、間で分ける。
        let lines = SegmentBuilder.segments(
            text: "助かりますじゃあ始めます",
            words: [word("助かります", 0.0, 1.0), word("じゃあ", 1.36, 1.6), word("始めます", 1.6, 2.0)],
            audioDuration: 2
        )
        #expect(lines.map(\.text) == ["助かります", "じゃあ始めます"])
    }

    @Test func gapEqualToMaxGapDoesNotSplit() {
        let lines = SegmentBuilder.segments(
            text: "あいう",
            words: [word("あ", 0.0, 1.0), word("いう", 1.25, 1.5)],
            audioDuration: 2,
            maxGap: 0.25
        )
        #expect(lines.map(\.text) == ["あいう"])
    }

    @Test func splitsBeforeExceedingMaxDuration() {
        let words = (0..<30).map { word("語", Double($0), Double($0) + 0.9) }
        let lines = SegmentBuilder.segments(
            text: String(repeating: "語", count: 30), words: words, audioDuration: 30)
        // 0〜19 秒で 20 語（19.9 − 0 ≤ 20）、20 語目で 20.9 − 0 > 20 になるので切る。
        #expect(lines.map(\.text.count) == [20, 10])
        #expect(lines.first?.end == 19.9)
    }

    @Test func wordNotFoundKeepsTimingAndItsTextJoinsANeighbour() {
        let lines = SegmentBuilder.segments(
            text: "今日は晴れ。",
            words: [word("今日は", 0.0, 0.5), word("雨", 0.5, 0.7), word("晴れ", 0.7, 1.0)],
            audioDuration: 1
        )
        #expect(lines.map(\.text) == ["今日は晴れ。"])
    }

    @Test func leadingTextGoesToFirstWordAndTrailingTextToLast() {
        let lines = SegmentBuilder.segments(
            text: "「えー」まず確認です」",
            words: [word("まず", 0.0, 0.3), word("確認です", 0.3, 0.8)],
            audioDuration: 1
        )
        #expect(lines.map(\.text) == ["「えー」まず確認です」"])
    }

    @Test func searchesOnlyWithinLookahead() {
        let filler = String(repeating: "ん", count: 45)
        let lines = SegmentBuilder.segments(
            text: filler + "目印",
            words: [word("目印", 5.0, 5.5)],
            audioDuration: 6,
            lookahead: 40
        )
        // 40 文字より先にあるので見つからず、文字の無い単位になる。残りの文字はその単位に付く。
        #expect(lines.map(\.text) == [filler + "目印"])
        #expect(lines.first?.start == 5.0)
    }
}
