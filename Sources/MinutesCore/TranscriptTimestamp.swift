import Foundation

/// 文字起こしの行頭の時刻。`TranscriptSegment.formattedLine` が書いた形だけを読む。
/// 録音の位置へ移る所と、アプリの出力かの確かめ（`MeetingTrash`）に使うので、`TranscriptLine` より厳しい。
package struct TranscriptTimestamp: Sendable, Equatable {
    /// `[` から `]` まで（UTF-16 の位置。`NSTextView` と同じ数え方）。
    package var range: NSRange
    /// 会議の頭からの秒。
    package var seconds: Int

    package init(range: NSRange, seconds: Int) {
        self.range = range
        self.seconds = seconds
    }

    /// `[MM:SS] ` か `[H:MM:SS] ` で始まる行を探す。発言の途中の時刻や、範囲の外の数字は拾わない。
    package static func all(in transcript: String) -> [TranscriptTimestamp] {
        let units = Array(transcript.utf16)
        var found: [TranscriptTimestamp] = []
        var line = 0
        while line < units.count {
            if let (length, seconds) = parse(units[line...]) {
                found.append(TranscriptTimestamp(range: NSRange(location: line, length: length), seconds: seconds))
            }
            guard let end = units[line...].firstIndex(of: 10) else { break }
            line = end + 1
        }
        return found
    }

    private static func parse(_ line: ArraySlice<UInt16>) -> (length: Int, seconds: Int)? {
        guard line.first == UInt16(UInt8(ascii: "[")) else { return nil }
        // いちばん長い `[99:59:59]` まで見る。
        guard let close = line.prefix(10).firstIndex(of: UInt16(UInt8(ascii: "]"))),
            close + 1 < line.endIndex, line[close + 1] == UInt16(UInt8(ascii: " "))
        else { return nil }
        let fields = line[(line.startIndex + 1)..<close].split(
            separator: UInt16(UInt8(ascii: ":")), omittingEmptySubsequences: false)
        let numbers = fields.compactMap { field -> Int? in
            guard field.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return field.reduce(0) { $0 * 10 + Int($1 - 48) }
        }
        guard numbers.count == fields.count, (2...3).contains(fields.count),
            fields.suffix(2).allSatisfy({ $0.count == 2 }), numbers.suffix(2).allSatisfy({ $0 < 60 })
        else { return nil }
        if fields.count == 3 {
            // 1 時間に満たなければ時を書かないので、0 時間や 0 埋めの時は別のものとみなす。
            guard (1...2).contains(fields[0].count), fields[0].first != 48 else { return nil }
        }
        return (close + 1 - line.startIndex, numbers.reduce(0) { $0 * 60 + $1 })
    }
}
