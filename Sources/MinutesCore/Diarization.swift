import Foundation

/// 話者分離の結果（1 本の音声、または 2 本をまとめたもの）。時刻は音声の頭からの秒。
public struct Diarization: Sendable, Equatable, Codable {
    public struct Turn: Sendable, Equatable, Codable {
        public var start: Double
        public var end: Double
        /// `SPEAKER_0` など。2 本をまとめたあとは `R_SPEAKER_0`・`M_SPEAKER_0`。
        public var speaker: String

        public init(start: Double, end: Double, speaker: String) {
            self.start = start
            self.end = end
            self.speaker = speaker
        }
    }

    /// 開始の順に並んだ区間。
    public var turns: [Turn]
    /// 話者ごとの話した時間（秒）。重なった所も含む。
    public var speakingTimes: [String: Double]
    /// 話者ごとの声の特徴（L2 正規化済み）。計算できなかった話者は入らない。
    public var embeddings: [String: [Float]]

    public init(turns: [Turn], speakingTimes: [String: Double] = [:], embeddings: [String: [Float]] = [:]) {
        self.turns = turns
        self.speakingTimes = speakingTimes
        self.embeddings = embeddings
    }

    /// 区間を後ろへずらす（マイク側の `micDelay`）。話した時間と声は変わらない。
    package func shifted(by offset: Double) -> Diarization {
        guard offset != 0 else { return self }
        var copy = self
        copy.turns = turns.map { Turn(start: $0.start + offset, end: $0.end + offset, speaker: $0.speaker) }
        return copy
    }
}

/// 2 本の録音で、話者がどちらの音声のものかを表すラベル。
/// 番号は付け替えず、相手側に `R_`、マイク側に `M_` を前に付ける。
public struct SpeakerKey: Sendable, Equatable, Hashable {
    public enum Side: Sendable, Equatable, Hashable {
        case remote
        case local
        /// 1 本の音声（前に何も付けない）。
        case single
    }

    public var side: Side
    public var id: String

    public init(side: Side, id: String) {
        self.side = side
        self.id = id
    }

    /// `R_SPEAKER_0` などを読む。前に何も付いていなければ `.single`。
    public init(encoded: String) {
        if encoded.hasPrefix("R_") {
            self.init(side: .remote, id: String(encoded.dropFirst(2)))
        } else if encoded.hasPrefix("M_") {
            self.init(side: .local, id: String(encoded.dropFirst(2)))
        } else {
            self.init(side: .single, id: encoded)
        }
    }

    public var encoded: String {
        switch side {
        case .remote: "R_" + id
        case .local: "M_" + id
        case .single: id
        }
    }
}

extension Diarization {
    /// 2 本の話者分離をまとめる。ラベルに `R_`・`M_` を付けて、開始の順に並べる。
    package static func mergingTracks(remote: Diarization, local: Diarization) -> Diarization {
        func prefixed(_ diarization: Diarization, _ side: SpeakerKey.Side) -> Diarization {
            let key = { (label: String) in SpeakerKey(side: side, id: label).encoded }
            return Diarization(
                turns: diarization.turns.map { Turn(start: $0.start, end: $0.end, speaker: key($0.speaker)) },
                speakingTimes: Dictionary(
                    uniqueKeysWithValues: diarization.speakingTimes.map { (key($0.key), $0.value) }),
                embeddings: Dictionary(uniqueKeysWithValues: diarization.embeddings.map { (key($0.key), $0.value) })
            )
        }
        let app = prefixed(remote, .remote)
        let mic = prefixed(local, .local)
        // 開始が同じなら並べる前の順（相手側が先）を保つ。
        let turns = (app.turns + mic.turns).enumerated()
            .sorted {
                $0.element.start != $1.element.start ? $0.element.start < $1.element.start : $0.offset < $1.offset
            }
            .map(\.element)
        return Diarization(
            turns: turns,
            speakingTimes: app.speakingTimes.merging(mic.speakingTimes) { first, _ in first },
            embeddings: app.embeddings.merging(mic.embeddings) { first, _ in first }
        )
    }
}
