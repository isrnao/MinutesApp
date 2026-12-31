/// 文字起こしの 1 行の、行頭の時刻と話者ラベル（`[MM:SS] 話者: 本文`）。
/// 参加者欄・話者なしの注意書き・期限の確認で同じ読み方をする。桁や範囲は確かめない（録音の位置に使う時刻は `TranscriptTimestamp`）。
struct TranscriptLine {
    /// 半角のコロンと空白の前にある、41 字までの名前。無ければ nil（話者なしの行など）。
    let label: Substring?

    /// 行頭に時刻が無ければ nil（注記の行など）。
    init?(_ line: Substring) {
        guard let time = Self.timestamp(of: line) else { return nil }
        label = line[time.endIndex...].prefixMatch(of: /\s*([^:：\s][^:：\n]{0,40}?):\s/)?.1
    }

    static func all(in transcript: String) -> [TranscriptLine] {
        transcript.split(whereSeparator: \.isNewline).compactMap(TranscriptLine.init)
    }

    /// `[` から `]` まで。
    static func timestamp(of line: Substring) -> Substring? {
        line.prefixMatch(of: /\[(?:\d+:)?\d{1,2}:\d{2}\]/)?.output
    }
}
