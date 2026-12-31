import Foundation

/// 話者分離の結果（1 本の音声、または 2 本をまとめたもの）。時刻は音声の頭からの秒。
public struct Diarization: Sendable, Equatable, Codable {
    public struct Turn: Sendable, Equatable, Codable {
        public var start: Double
        public var end: Double
        /// 「話者1」など。2 本をまとめたあとは「相手側の話者1」「マイク側の話者1」。
        public var speaker: String

        public init(start: Double, end: Double, speaker: String) {
            self.start = start
            self.end = end
            self.speaker = speaker
        }

        /// 前の版で保存した呼び名も読めるようにする。
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                start: try container.decode(Double.self, forKey: .start),
                end: try container.decode(Double.self, forKey: .end),
                speaker: SpeakerLabel.current(try container.decode(String.self, forKey: .speaker)))
        }

        private enum CodingKeys: String, CodingKey { case start, end, speaker }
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

    private enum CodingKeys: String, CodingKey { case turns, speakingTimes, embeddings }

    /// 前の版で保存した呼び名も読めるようにする。
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            turns: try container.decode([Turn].self, forKey: .turns),
            speakingTimes: SpeakerLabel.current(try container.decode([String: Double].self, forKey: .speakingTimes)),
            embeddings: SpeakerLabel.current(try container.decode([String: [Float]].self, forKey: .embeddings)))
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
/// 番号は付け替えず、「相手側の」「マイク側の」を前に付ける。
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

    /// 「相手側の話者1」などを読む。前に何も付いていなければ `.single`。
    public init(encoded: String) {
        if encoded.hasPrefix(SpeakerLabel.otherSidePrefix) {
            self.init(side: .remote, id: String(encoded.dropFirst(SpeakerLabel.otherSidePrefix.count)))
        } else if encoded.hasPrefix(SpeakerLabel.ownSidePrefix) {
            self.init(side: .local, id: String(encoded.dropFirst(SpeakerLabel.ownSidePrefix.count)))
        } else {
            self.init(side: .single, id: encoded)
        }
    }

    public var encoded: String {
        switch side {
        case .remote: SpeakerLabel.otherSidePrefix + id
        case .local: SpeakerLabel.ownSidePrefix + id
        case .single: id
        }
    }
}

extension Diarization {
    /// ラベルにどちらの音声かの前置きを付ける。すでに前置きがあるものはそのまま。
    package func prefixed(_ side: SpeakerKey.Side) -> Diarization {
        guard side != .single else { return self }
        let key = { (label: String) -> String in
            let parsed = SpeakerKey(encoded: label)
            guard parsed.side == .single else { return label }
            return SpeakerKey(side: side, id: parsed.id).encoded
        }
        return Diarization(
            turns: turns.map { Turn(start: $0.start, end: $0.end, speaker: key($0.speaker)) },
            speakingTimes: Dictionary(
                speakingTimes.map { (key($0.key), $0.value) }, uniquingKeysWith: { first, _ in first }),
            embeddings: Dictionary(embeddings.map { (key($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        )
    }

    /// 2 本の話者分離をまとめる。ラベルにどちらの音声かの前置きを付けて、開始の順に並べる。
    package static func mergingTracks(remote: Diarization, local: Diarization) -> Diarization {
        let app = remote.prefixed(.remote)
        let mic = local.prefixed(.local)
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
