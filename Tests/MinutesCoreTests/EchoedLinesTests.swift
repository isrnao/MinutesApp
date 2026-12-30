import Testing

@testable import MinutesCore

/// 会話はすべて架空。
@Suite struct EchoedLinesTests {
    private func line(_ start: Double, _ end: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(start: start, end: end, text: text)
    }

    private let remote = [
        TranscriptSegment(start: 10, end: 11.2, text: "お疲れ様です。"),
        TranscriptSegment(start: 16, end: 20, text: "まず先週お願いしてた問い合わせフォームの改修、どうなりました?"),
        TranscriptSegment(start: 22.3, end: 24.1, text: "それはリリース前に直したいですね。"),
        TranscriptSegment(start: 37, end: 42.5, text: "はい、えーと、今オープンが42件ですよね。"),
    ]

    private func kept(_ local: [TranscriptSegment], micDelay: Double = 0, removal: RemovedLevels? = nil) -> [String] {
        let result = EchoedLines(remote: remote, micDelay: micDelay, removal: removal).split(local)
        #expect(result.kept.count + result.echoed.count == local.count)
        return result.kept.map(\.text)
    }

    @Test func sameWordsAtTheSameTimeAreEcho() {
        #expect(kept([line(10.2, 11.4, "お疲れ様です"), line(16.2, 20.1, "まず先週の改修、どうなりました？")]).isEmpty)
        // 全角と半角の違いは数えない。
        #expect(kept([line(39.5, 42.6, "今オープンが４２件ですよね")]).isEmpty)
    }

    @Test func overlappingSpeechAndRepliesStay() {
        let spoken = [
            line(17, 18.5, "これはマイクの確認です。"),
            // 相手の言葉を、聞き終えてから繰り返した。
            line(42.7, 44, "はい、42件です。"),
            line(60, 61, "お疲れ様です。"),
        ]
        #expect(kept(spoken) == spoken.map(\.text))
    }

    @Test func shortRepliesNeedTheSameBeginning() {
        #expect(kept([line(37.2, 37.6, "はい。")]).isEmpty)
        #expect(kept([line(40, 40.4, "はい。"), line(17, 17.3, "ええ")]) == ["はい。", "ええ"])
    }

    @Test func microphoneDelayAlignsTheTwoRecordings() {
        // マイクの録音が 3 秒遅れて始まった。
        #expect(kept([line(7.2, 8.4, "お疲れ様です。")], micDelay: 3).isEmpty)
        #expect(kept([line(7.2, 8.4, "お疲れ様です。")]) == ["お疲れ様です。"])
    }

    @Test func pieceOfAnEchoedSentenceIsJudgedWithTheRest() {
        // 「それでは」だけでは決められないが、続きと合わせると相手の発言と同じ。
        #expect(kept([line(22.4, 22.7, "それでは"), line(23.2, 24.2, "すでに直したいですね。")]).isEmpty)
        #expect(kept([line(22.4, 22.7, "それでは")]) == ["それでは"])
        // 回り込みの続きに自分の発言がつながっても、長い行は残す。
        let joined = [line(16.2, 18.5, "まず先週お願いしてた問い合わせフォームの改修"), line(18.9, 20, "資料は後で送っておきます。")]
        #expect(kept(joined) == ["資料は後で送っておきます。"])
        // 前の行が句点で終わっていれば、別の文として扱う。
        let own = line(21.5, 22.2, "なるほどです。")
        #expect(kept([own, line(22.5, 24.2, "リリース前に直したいですね。")]) == ["なるほどです。"])
    }

    @Test func nearlyRemovedSoundIsEchoWhateverTheWords() {
        // 除去で 26 dB 下がった所（22 秒台）と、下がらなかった所（17 秒台）。
        let before = [Float](repeating: 0.2, count: 30 * ModelAudio.sampleRate)
        var after = before
        for index in (22 * ModelAudio.sampleRate)..<(24 * ModelAudio.sampleRate) { after[index] = 0.01 }
        let removal = RemovedLevels(before: before, after: after)
        #expect(abs(removal.decibels(from: 22.4, to: 23.1) - 26) < 0.1)
        #expect(removal.decibels(from: 17, to: 18) == 0)
        #expect(removal.decibels(from: 40, to: 41) == 0)
        let garbled = [line(17, 18, "別の言葉です"), line(22.4, 23.1, "聞き違えた言葉")]
        #expect(kept(garbled, removal: removal) == ["別の言葉です"])
        #expect(kept(garbled).count == 2)
        // 相手が話していない間は、下がり方だけでは外さない。
        let alone = EchoedLines(remote: [], micDelay: 0, removal: removal).split(garbled)
        #expect(alone.kept.count == 2)
    }

    @Test func silencingTouchesOnlyTheLines() {
        let track = TrackAudio(track: .local, samples: [Float](repeating: 1, count: 3 * ModelAudio.sampleRate))
        let muted = track.silenced(during: [line(1, 2, "x"), line(2.5, 99, "y")])
        #expect(muted.track == .local)
        #expect(muted.samples.count == track.samples.count)
        #expect(muted.samples[..<16_000].allSatisfy { $0 == 1 })
        #expect(muted.samples[16_000..<32_000].allSatisfy { $0 == 0 })
        #expect(muted.samples[32_000..<40_000].allSatisfy { $0 == 1 })
        #expect(muted.samples[40_000...].allSatisfy { $0 == 0 })
    }
}
