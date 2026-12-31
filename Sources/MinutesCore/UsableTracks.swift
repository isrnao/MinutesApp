/// 2 本の録音のうち、文字起こしに使える音声。`jobs.json` に名前のまま保存する。
package enum UsableTracks: String, Sendable, Equatable, Codable {
    case bothSides
    /// 設定でマイクを除外。ファイルの有無や長さは確認しない。
    case microphoneExcluded
    case otherSideOnly
    case microphoneOnly
    case unusable

    /// 認識できる最短の長さちょうどの音声も使う。
    package init(appFrames: Int, micFrames: Int) {
        let app = appFrames >= Tuning.minimumTranscribableFrames
        let mic = micFrames >= Tuning.minimumTranscribableFrames
        self = app && mic ? .bothSides : app ? .otherSideOnly : mic ? .microphoneOnly : .unusable
    }

    /// 前の版で保存した名前も読めるようにする。
    package init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let name = try container.decode(String.self)
        let former: [String: Self] = [
            "both": .bothSides, "appOnly": .otherSideOnly, "micOnly": .microphoneOnly, "neither": .unusable,
        ]
        guard let value = Self(rawValue: name) ?? former[name] else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "知らない音声の種類")
        }
        self = value
    }

    package var carriesApp: Bool { self != .microphoneOnly && self != .unusable }
    package var carriesMic: Bool { self == .bothSides || self == .microphoneOnly }

    /// 使えなかった側と、使った側。
    private var gap: (missing: String, used: String)? {
        switch self {
        case .otherSideOnly: ("マイク", "相手側")
        case .microphoneOnly: ("相手側", "マイク")
        case .bothSides, .unusable, .microphoneExcluded: nil
        }
    }

    package var warning: MeetingWarning? {
        switch self {
        case .otherSideOnly: .microphoneUnusable
        case .microphoneOnly: .otherSideUnusable
        case .bothSides, .unusable, .microphoneExcluded: nil
        }
    }

    /// 文字起こしの先頭に置く注記。
    package var transcriptNote: String? {
        gap.map { "※ 録音の注記: \($0.missing)の音声が無いか短すぎたため、\($0.used)の音声だけの文字起こしです。" }
    }
}
