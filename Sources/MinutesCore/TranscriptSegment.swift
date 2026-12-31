import Foundation

/// 文字起こしの 1 行。時刻は音声の頭からの秒（`Tuning` の説明を参照）。
package struct TranscriptSegment: Sendable, Equatable, Codable {
    package var start: Double
    package var end: Double
    package var text: String
    /// 話者のラベルか名前。空なら話者なしで書く。
    package var speaker: String
    /// 音源は表示名と独立させる。旧形式の保存済み行では nil。
    package var track: Track?

    package init(start: Double, end: Double, text: String, speaker: String = "") {
        self.start = start
        self.end = end
        self.text = text
        self.speaker = speaker
    }

    package func shifted(by offset: Double) -> TranscriptSegment {
        var copy = self
        copy.start += offset
        copy.end += offset
        return copy
    }

    /// `[MM:SS]`。1 時間以上は `[H:MM:SS]`。秒は切り捨て。
    package var formattedTimestamp: String { "[\(Self.clock(start))]" }

    /// `MM:SS`。1 時間以上は `H:MM:SS`。秒は切り捨て。
    package static func clock(_ time: Double) -> String {
        let total = Int(time)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }

    /// `[MM:SS] 話者: 本文`。話者が空なら `[MM:SS] 本文`。
    package var formattedLine: String {
        speaker.isEmpty ? "\(formattedTimestamp) \(text)" : "\(formattedTimestamp) \(speaker): \(text)"
    }
}

extension [TranscriptSegment] {
    /// ファイルに書く文字起こしの全文。注記があれば、先頭に置いて空行を 1 つ挟む。
    package func transcriptText(note: String?) -> String {
        let body = map(\.formattedLine).joined(separator: "\n")
        guard let note, !note.isEmpty else { return body }
        guard !body.isEmpty else { return note }
        return note + "\n\n" + body
    }
}
