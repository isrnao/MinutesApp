import Accelerate
import Foundation

/// マイク側の行のうち、スピーカーから回り込んだ相手の声が文字になったものを見分ける。
///
/// エコー除去の後にわずかに残った声や、除去が動かなかった会議の回り込みは、相手側の行と同じ時刻に、ほぼ同じ文になる。
/// 時刻がほとんど重ならない行（相手の言葉を聞いた後の復唱）と、同じ時刻でも言葉が違う行（相手の声に重ねた自分の発言）は残す。
package struct EchoedLines {
    /// 相手側の行。時刻は相手側の録音の頭から。
    let remote: [TranscriptSegment]
    /// マイク − 相手側（秒）。
    let micDelay: Double
    /// エコー除去で下がった音量。除去した音声を使ったときだけ。
    let removal: RemovedLevels?

    package init(remote: [TranscriptSegment], micDelay: Double, removal: RemovedLevels?) {
        self.remote = remote
        self.micDelay = micDelay
        self.removal = removal
    }

    /// - Parameter local: マイク側の行。時刻はマイクの録音の頭から。
    /// - Returns: 残す行と、回り込みとみなした行（どちらも元の時刻と順のまま）。
    package func split(_ local: [TranscriptSegment]) -> (kept: [TranscriptSegment], echoed: [TranscriptSegment]) {
        var kept: [TranscriptSegment] = []
        var echoed: [TranscriptSegment] = []
        for sentence in Self.sentences(local) {
            // 途中の間で切れた短い断片は、それだけでは決めにくいので、1 文につないだ形でも調べる。
            // 長い行には使わない（回り込みの続きにつながった自分の発言を、一緒に外してしまう）。
            let whole = sentence.count > 1 && isEcho(Self.joined(sentence))
            for line in sentence {
                let isFragment = Self.normalized(line.text).count < Tuning.echoFragment
                if isEcho(line) || (whole && isFragment) { echoed.append(line) } else { kept.append(line) }
            }
        }
        return (kept, echoed)
    }

    /// 句点で終わらないまま短い間で切れた行を、次の行と同じ文にまとめる。
    private static func sentences(_ lines: [TranscriptSegment]) -> [[TranscriptSegment]] {
        var sentences: [[TranscriptSegment]] = []
        for line in lines {
            if let previous = sentences.last?.last, line.start - previous.end <= Tuning.echoSentenceGap,
                let last = previous.text.last(where: { !$0.isWhitespace }), !Tuning.sentenceEnds.contains(last)
            {
                sentences[sentences.count - 1].append(line)
            } else {
                sentences.append([line])
            }
        }
        return sentences
    }

    private static func joined(_ lines: [TranscriptSegment]) -> TranscriptSegment {
        TranscriptSegment(
            start: lines.first?.start ?? 0, end: lines.last?.end ?? 0, text: lines.map(\.text).joined())
    }

    private func isEcho(_ local: TranscriptSegment) -> Bool {
        let line = local.shifted(by: micDelay)
        // 回り込みは相手側より少し遅れる。その分だけ、相手側の行の終わりを延ばして重なりを数える。
        let nearby = remote.filter { $0.start < line.end && $0.end + Tuning.echoLineLag > line.start }
        guard !nearby.isEmpty else { return false }
        // マイクの音のほとんどが相手の声として消えていれば、文字になったのは消え残りだけ。
        if let removal, removal.decibels(from: local.start, to: local.end) >= Tuning.echoLineRemoval { return true }

        let words = Self.normalized(line.text)
        if words.count < Tuning.echoShortLine {
            // 「はい」のような短い返事は、相手の長い発言のどこかに偶然含まれる。同じ頃に、同じ言葉で始まるときだけ。
            return !words.isEmpty
                && nearby.contains {
                    abs(line.start - $0.start) <= Tuning.echoLineLag && Self.normalized($0.text).starts(with: words)
                }
        }
        let covered = nearby.reduce(0.0) {
            $0 + max(0, min(line.end, $1.end + Tuning.echoLineLag) - max(line.start, $1.start))
        }
        guard covered >= (line.end - line.start) * Tuning.echoLineOverlap else { return false }
        let spoken = Set(Self.pairs(nearby.flatMap { Self.normalized($0.text) }))
        let mine = Self.pairs(words)
        return Double(mine.count { spoken.contains($0) }) >= Double(mine.count) * Tuning.echoLineSimilarity
    }

    /// 句読点・空白と、全角・半角や大文字・小文字の違いを除く。
    private static func normalized(_ text: String) -> [Character] {
        text.precomposedStringWithCompatibilityMapping.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// 隣り合う 2 文字の組。
    private static func pairs(_ text: [Character]) -> [String] {
        zip(text, text.dropFirst()).map { String([$0, $1]) }
    }
}

/// エコー除去の前と後の、0.1 秒ごとの音の強さ。行ごとに、除去で下がった音量を調べる。
package struct RemovedLevels: Sendable {
    private static let framesPerSecond = 10.0
    private let before: [Float]
    private let after: [Float]

    package init(before: [Float], after: [Float]) {
        self.before = Self.powers(before)
        self.after = Self.powers(after)
    }

    /// 下がった音量（dB）。範囲が録音の外なら 0。
    func decibels(from start: Double, to end: Double) -> Float {
        let count = min(before.count, after.count)
        let first = min(max(0, Int(start * Self.framesPerSecond)), count)
        let last = min(max(first, Int((end * Self.framesPerSecond).rounded(.up))), count)
        guard first < last else { return 0 }
        // 無音どうしを比べて大きな差にしないよう、ごく小さい値を足す。
        let floor: Float = 1e-12
        return 10 * log10f((vDSP.sum(before[first..<last]) + floor) / (vDSP.sum(after[first..<last]) + floor))
    }

    private static func powers(_ samples: [Float]) -> [Float] {
        let length = Int(Double(ModelAudio.sampleRate) / framesPerSecond)
        return stride(from: 0, to: samples.count, by: length).map {
            vDSP.sumOfSquares(samples[$0..<min($0 + length, samples.count)])
        }
    }
}

extension TrackAudio {
    /// 行の間だけを無音にした写し。
    package func silenced(during lines: [TranscriptSegment]) -> TrackAudio {
        var muted = samples
        let rate = Double(ModelAudio.sampleRate)
        for line in lines {
            let start = min(max(0, Int(line.start * rate)), muted.count)
            let end = min(max(start, Int(line.end * rate)), muted.count)
            for index in start..<end { muted[index] = 0 }
        }
        return TrackAudio(track: track, samples: muted)
    }
}
