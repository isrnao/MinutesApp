/// 録音と処理で残す警告。保存と JSON には種類の名前を、メニューとコマンド版には `message` を出す。
package enum MeetingWarning: String, Sendable, CaseIterable {
    // 録音
    case microphoneUnavailable
    case otherSideAudioLost
    case microphoneAudioLost
    case otherSideSilent
    case microphoneSilent
    case otherSideRebuildFailed
    case microphoneRebuildFailed
    case recordingNotFinalized
    case mixNotWritten
    case recoveredRecording
    // 文字起こしとエコー除去
    case otherSideUnusable
    case microphoneUnusable
    case otherSideNotTranscribed
    case microphoneNotTranscribed
    case audioNotTranscribed
    case otherSidePartlyTranscribed
    case microphonePartlyTranscribed
    case audioPartlyTranscribed
    case echoModelMissing
    case echoRemovalFailed
    case echoRemovalTooWeak
    case echoRemovalHarmful
    case echoRemovalUnconfirmed
    // 話者
    case diarizationFailed
    case knownVoicesUnreadable
    case knownVoicesNotSaved
    case voicesNotLearned
    case ambiguousLinesOmitted
    // 仕上げ
    case transcriptNotRewritten
    case recordingNotMoved
    case glossaryUnreadable
    case minutesFailed
    /// 知らない種類。新しい版が書いた一覧を、読めないファイルにしない。
    case unknown

    package var message: String {
        switch self {
        case .microphoneUnavailable: "マイクを使えなかったため、相手側だけを録音しました。"
        case .otherSideAudioLost: "相手側の録音に、書き込めずに欠けた所があります。"
        case .microphoneAudioLost: "マイクの録音に、書き込めずに欠けた所があります。"
        case .otherSideSilent: "相手側の録音に、60秒以上続く無音があります。"
        case .microphoneSilent: "マイクの録音に、60秒以上続く無音があります。"
        case .otherSideRebuildFailed: "相手側の録音を途中で再開できませんでした。"
        case .microphoneRebuildFailed: "マイクの録音を途中で再開できませんでした。"
        case .recordingNotFinalized: "録音のファイルを仕上げられませんでした。"
        case .mixNotWritten: "ミックスか録音の情報を書き込めませんでした。"
        case .recoveredRecording: "アプリが途中で終了したため、残っていた録音から処理しました。"
        case .otherSideUnusable: "相手側の音声が無いか短すぎるため、マイクだけを文字起こししました。"
        case .microphoneUnusable: "マイクの音声が無いか短すぎるため、相手側だけを文字起こししました。"
        case .otherSideNotTranscribed: "相手側の音声を文字起こしできませんでした。"
        case .microphoneNotTranscribed: "マイクの音声を文字起こしできませんでした。"
        case .audioNotTranscribed: "音声を文字起こしできませんでした。"
        case .otherSidePartlyTranscribed: "相手側の音声の一部を文字起こしできませんでした。"
        case .microphonePartlyTranscribed: "マイクの音声の一部を文字起こしできませんでした。"
        case .audioPartlyTranscribed: "音声の一部を文字起こしできませんでした。"
        case .echoModelMissing: "エコー除去のモデルが無いため、マイクは元の音声を使いました。"
        case .echoRemovalFailed: "エコー除去に失敗したため、マイクは元の音声を使いました。"
        case .echoRemovalTooWeak: "エコー除去の効果がほとんど無かったため、マイクは元の音声を使いました。"
        case .echoRemovalHarmful: "エコー除去で相手の声以外の音が変わったため、マイクは元の音声を使いました。"
        case .echoRemovalUnconfirmed: "エコー除去の効果を確かめられなかったため、マイクは元の音声を使いました。"
        case .diarizationFailed: "話者を分けられませんでした。"
        case .knownVoicesUnreadable: "登録した声を読み込めず、話者の名前を照合できませんでした。"
        case .knownVoicesNotSaved: "声の登録を保存できませんでした。"
        case .voicesNotLearned: "声の特徴を使えず、登録できなかった話者がいます。"
        case .ambiguousLinesOmitted: "前の版の録音で、どちら側か区別できない行を省きました。"
        case .transcriptNotRewritten: "話者名を入れた文字起こしを保存できませんでした。"
        case .recordingNotMoved: "録音のファイルを保存先へ移せませんでした。"
        case .glossaryUnreadable: "用語集を読み込めず、用語の補正をしませんでした。"
        case .minutesFailed: "議事録を作成できませんでした。文字起こしは保存済みです。"
        case .unknown: "内容の分からない警告があります。"
        }
    }

    /// 発言が欠けたことを示す警告か。メニューでは件数にまとめず、文を出す。
    package var isLoss: Bool {
        switch self {
        case .otherSideRebuildFailed, .microphoneRebuildFailed, .otherSideNotTranscribed, .microphoneNotTranscribed,
            .audioNotTranscribed, .otherSidePartlyTranscribed, .microphonePartlyTranscribed, .audioPartlyTranscribed:
            true
        default: false
        }
    }
}

extension MeetingWarning: Codable {
    package init(from decoder: any Decoder) throws {
        let name = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: name) ?? Self.former[name] ?? .unknown
    }

    /// 前の版は文のまま保存した。処理待ちの会議に残っているので読む。
    private static let former: [String: Self] = {
        let english: [String: Self] = [
            "Microphone could not be opened — recording the meeting app only": .microphoneUnavailable,
            "Meeting app recording lost audio during writing": .otherSideAudioLost,
            "Microphone recording lost audio during writing": .microphoneAudioLost,
            "The meeting app audio was silent for over 60 seconds": .otherSideSilent,
            "The microphone was silent for over 60 seconds": .microphoneSilent,
            "Recording file could not be finalized": .recordingNotFinalized,
            "Mix or metadata could not be written": .mixNotWritten,
            "Recovered after an unexpected stop": .recoveredRecording,
            "Transcription of the app track failed": .otherSideNotTranscribed,
            "Transcription of the mic track failed": .microphoneNotTranscribed,
            "Speaker diarization failed": .diarizationFailed,
            "Known voices could not be read": .knownVoicesUnreadable,
        ]
        // 日本語だった警告（エコー除去・音声の有無・議事録の失敗）は、文を変えていない。
        return english.merging(allCases.map { ($0.message, $0) }) { old, _ in old }
    }()
}
