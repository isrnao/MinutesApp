/// 2 本の録音のうち、文字起こしに使える音声。`jobs.json` に名前のまま保存するので、項目名は変えない。
public enum UsableTracks: String, Sendable, Equatable, Codable {
    case both
    /// 設定でマイクを除外。ファイルの有無や長さは確認しない。
    case microphoneExcluded
    case appOnly
    case micOnly
    case neither

    /// 認識できる最短の長さちょうどの音声も使う。
    public init(appFrames: Int, micFrames: Int) {
        let app = appFrames >= Tuning.minimumTranscribableFrames
        let mic = micFrames >= Tuning.minimumTranscribableFrames
        self = app && mic ? .both : app ? .appOnly : mic ? .micOnly : .neither
    }

    public var carriesApp: Bool { self != .micOnly && self != .neither }
    public var carriesMic: Bool { self == .both || self == .micOnly }

    /// 使えなかった側と、使った側。
    private var gap: (missing: String, used: String)? {
        switch self {
        case .appOnly: ("マイク", "相手側")
        case .micOnly: ("相手側", "マイク")
        case .both, .neither, .microphoneExcluded: nil
        }
    }

    /// 処理の記録に残す警告。
    public var warning: String? {
        gap.map { "\($0.missing)の音声が無いか短すぎるため、\($0.used)だけを文字起こししました。" }
    }

    /// 文字起こしの先頭に置く注記。
    public var transcriptNote: String? {
        gap.map { "※ 録音の注記: \($0.missing)の音声が無いか短すぎたため、\($0.used)の音声だけの文字起こしです。" }
    }
}
