import Foundation

/// 認識した単語の時刻。時刻は音声の頭からの秒。
package struct WordTiming: Sendable, Equatable {
    package var word: String
    package var start: Double
    package var end: Double

    package init(word: String, start: Double, end: Double) {
        self.word = word
        self.start = start
        self.end = end
    }
}

/// 認識した全文と単語の時刻から、文字起こしの行を作る。
///
/// 単語の時刻には句読点が付かない（日本語では、デコーダーのピースごとに 1 件）。単語を全文の中で探して当て直し、
/// 単語と単語の間の文字（句読点・時刻の無い語）は前の単語に付けるので、行は全文の文字をすべて持つ。
/// 句点の後、間が `Tuning.lineMaxGap` を超える所、行が `Tuning.lineMaxDuration` を超える所で切る。
/// 間で切るのは、認識モデルが話者の切り替わりに句点を打たない所（「…助かりますじゃあ…」）で 2 人を分けるため。
package enum SegmentBuilder {
    private struct Unit {
        var text: String
        var start: Double
        var end: Double
    }

    package static func segments(
        text: String,
        words: [WordTiming],
        audioDuration: Double,
        maxGap: Double = Tuning.lineMaxGap,
        maxDuration: Double = Tuning.lineMaxDuration,
        lookahead: Int = Tuning.wordSearchLookahead
    ) -> [TranscriptSegment] {
        guard !words.isEmpty else {
            // 時刻が 1 つも無ければ、全文を 1 行にする。
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [TranscriptSegment(start: 0, end: audioDuration, text: trimmed)]
        }
        let units = alignedUnits(text: Array(text), words: words, lookahead: lookahead)
        return lines(from: units, maxGap: maxGap, maxDuration: maxDuration)
    }

    /// 1. 時刻のある単語ごとに 1 つ。次の単語までの文字を持たせる。
    private static func alignedUnits(text chars: [Character], words: [WordTiming], lookahead: Int) -> [Unit] {
        var units: [Unit] = []
        var cursor = 0
        for word in words {
            let needle = Array(word.word.trimmingCharacters(in: .whitespaces))
            guard let position = find(needle, in: chars, from: cursor, lookahead: lookahead) else {
                // 全文の中に見つからない: 時刻だけ残し、文字は持たせない。その語の文字は隣の単語に付く。
                units.append(Unit(text: "", start: word.start, end: word.end))
                continue
            }
            let gap = String(chars[cursor..<position])
            if units.isEmpty {
                units.append(Unit(text: gap + String(needle), start: word.start, end: word.end))
            } else {
                units[units.count - 1].text += gap
                units.append(Unit(text: String(needle), start: word.start, end: word.end))
            }
            cursor = position + needle.count
        }
        if cursor < chars.count, !units.isEmpty {
            units[units.count - 1].text += String(chars[cursor...])
        }
        return units
    }

    private static func find(_ needle: [Character], in chars: [Character], from cursor: Int, lookahead: Int) -> Int? {
        guard !needle.isEmpty else { return nil }
        let last = min(chars.count - needle.count, cursor + lookahead)
        guard last >= cursor else { return nil }
        for position in cursor...last where chars[position..<(position + needle.count)].elementsEqual(needle) {
            return position
        }
        return nil
    }

    /// 2. 単語をつないで行にする。
    private static func lines(from units: [Unit], maxGap: Double, maxDuration: Double) -> [TranscriptSegment] {
        var segments: [TranscriptSegment] = []
        var current: Unit?
        func flush() {
            if let line = current {
                let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    segments.append(TranscriptSegment(start: line.start, end: max(line.end, line.start), text: trimmed))
                }
            }
            current = nil
        }
        for unit in units {
            if let line = current, unit.start - line.end > maxGap || unit.end - line.start > maxDuration {
                flush()
            }
            if current == nil {
                current = unit
            } else {
                current?.text += unit.text
                current?.end = unit.end
            }
            if let lastChar = unit.text.trimmingCharacters(in: .whitespaces).last,
                Tuning.sentenceEnds.contains(lastChar)
            {
                flush()
            }
        }
        flush()
        return segments
    }
}
