import Foundation
import MinutesCore

/// 1 件のジョブの入力。
package struct JobSpec: Sendable, Codable, Equatable {
    package enum Audio: Sendable, Codable, Equatable {
        /// 音声 1 本（取り込み）。
        case single(URL)
        /// 相手側とマイクの 2 本。`micDelay` はマイク − 相手側（秒）。
        case dual(app: URL, mic: URL, micDelay: Double)
    }

    package var id: UUID
    /// 会議名。取り込みではファイル名から取る。
    package var title: String
    /// 会議の開始。取り込みでは nil（会議日は「不明」になる）。
    package var meetingStart: Date?
    /// ジョブを受け付けた時刻。会議の開始が無いとき、ファイル名の日付に使う。
    package var enqueuedAt: Date
    package var audio: Audio
    /// アプリが録った録音。あれば、議事録を作る前に出力の録音フォルダへ移す。
    /// コマンド版に渡したファイルは動かさないので nil。
    package var recordings: RecordingFiles?
    /// 旧形式では nil。名前確認中に設定を変えても同じ場所に書き戻す。
    package var settings: JobSettings?
    /// 録音時の警告。以前の保存形式では nil。
    package var recordingWarnings: [MeetingWarning]?

    package init(
        id: UUID = UUID(), title: String, meetingStart: Date?, enqueuedAt: Date, audio: Audio,
        recordings: RecordingFiles? = nil
    ) {
        self.id = id
        self.title = title
        self.meetingStart = meetingStart
        self.enqueuedAt = enqueuedAt
        self.audio = audio
        self.recordings = recordings
    }

    /// 出力のファイル名の `<名前>`。
    package func basename(timeZone: TimeZone = .autoupdatingCurrent) -> String {
        OutputNaming.basename(title: title, start: meetingStart ?? enqueuedAt, id: id, timeZone: timeZone)
    }
}

/// エコーの判定の結果（処理の記録に残す。中身の文章は入らない）。
package struct EchoReport: Sendable, Codable, Equatable {
    package var measured: Bool
    package var affected: Bool
    package var affectedWindowShare: Double
    package var windowsScored: Int
    package var windowsAffected: Int
    /// エコー除去の効き目の判定（行ったときだけ）。
    package var cancellation: String?
    /// 除去した音声を文字起こしに使ったか。
    package var removed: Bool = false

    /// 処理の記録の段階の名前。
    package static let stageName = "echoCancelling"

    package static let notMeasured = EchoReport(
        measured: false, affected: false, affectedWindowShare: 0, windowsScored: 0, windowsAffected: 0)

    package init(measured: Bool, affected: Bool, affectedWindowShare: Double, windowsScored: Int, windowsAffected: Int)
    {
        self.measured = measured
        self.affected = affected
        self.affectedWindowShare = affectedWindowShare
        self.windowsScored = windowsScored
        self.windowsAffected = windowsAffected
    }

    package init(_ leak: MicrophoneLeak) {
        self.init(
            measured: true, affected: leak.isAffected, affectedWindowShare: leak.affectedShare,
            windowsScored: leak.windowsScored, windowsAffected: leak.windowsAffected)
    }
}

/// 話者の当て方の形（`SpeakerAssigner.Topology` を保存できる形にしたもの）。
package enum LabelingPlan: Sendable, Codable, Equatable {
    case single(Diarization)
    case bothSides(remote: Diarization, local: Diarization)
    case remoteOnly(Diarization)
    case localOnly(Diarization)
    /// 話者分離が無い（失敗した）。文字起こしは下書きのまま。
    case none

    /// `jobs.json` に書く名前。前の版で保存した会議も読めるよう、変えない。
    private enum CodingKeys: String, CodingKey {
        case single
        case bothSides = "dualTrack"
        case remoteOnly, localOnly, none
    }

    var topology: SpeakerAssigner.Topology? {
        switch self {
        case .single(let diarization): .single(diarization)
        case .bothSides(let remote, let local): .bothSides(remote: remote, local: local)
        case .remoteOnly(let diarization): .remoteOnly(diarization)
        case .localOnly(let diarization): .localOnly(diarization)
        case .none: nil
        }
    }

    func microphoneLabels(_ labels: some Sequence<String>) -> Set<String> {
        switch self {
        case .bothSides, .localOnly: Set(labels.filter { SpeakerKey(encoded: $0).side == .local })
        case .single, .remoteOnly, .none: []
        }
    }

    /// 照合と名前付けに使う、まとめた結果。2 本の録音では、片側だけ成功しても前置きを付ける。
    var combined: Diarization? {
        switch self {
        case .single(let diarization): diarization
        case .remoteOnly(let diarization): diarization.prefixed(.remote)
        case .localOnly(let diarization): diarization.prefixed(.local)
        case .bothSides(let remote, let local): Diarization.mergingTracks(remote: remote, local: local)
        case .none: nil
        }
    }

    /// 前の版は、2 本の録音で片側だけ話者を分けられた会議のラベルを、前置きなしで保存した。その側の前置きを補う。
    func currentLabel(_ saved: String) -> String {
        let side: SpeakerKey.Side
        switch self {
        case .remoteOnly: side = .remote
        case .localOnly: side = .local
        case .single, .bothSides, .none: return saved
        }
        return SpeakerKey(encoded: saved).side == .single ? SpeakerKey(side: side, id: saved).encoded : saved
    }
}

/// 名前付けの前までの結果。アプリでは、名前付けを待つ間これを保存して、ほかのジョブを進める。
package struct AnalyzedJob: Sendable, Codable, Equatable {
    package var spec: JobSpec
    package var name: String
    package var viability: UsableTracks
    package var echo: EchoReport
    /// 話者の無い（2 本なら「相手側」「自分」の付いた）行。
    package var segments: [TranscriptSegment]
    package var plan: LabelingPlan
    package var naming: NamingRequest?
    package var warnings: [MeetingWarning]
    package var stageSeconds: [String: Double]
    package var transcriptPath: String
    package var workerPeakBytes: UInt64? = nil
    /// 文字起こしの先頭に置く注記。無いか、以前の保存形式なら nil。
    package var transcriptNote: String? = nil
}

/// 終わったジョブの記録（会議名は入れない）。
package struct JobReport: Sendable, Codable, Equatable {
    package enum Status: String, Sendable, Codable {
        case done, error
    }

    package var jobID: UUID
    package var name: String
    package var state: Status
    /// 失敗の内部の種類（調べるため）。利用者には `failureMessage` を出す。
    package var error: String?
    package var failureMessage: String? = nil
    package var warnings: [MeetingWarning]
    package var transcriptPath: String?
    package var protocolPath: String?
    package var echo: EchoReport
    package var viability: UsableTracks?
    /// 段階ごとの時間（秒）。キーは `transcribing`・`diarizing`・`generatingMinutes`。
    package var stages: [String: Double]
    package var peakFootprintBytes: UInt64?
    package var workerPeakBytes: UInt64? = nil
}

package struct JobSettings: Sendable, Codable, Equatable {
    package var outputRoot: URL
    /// `outputRoot` を、アプリを開き直した後も使うための権利。前の版で入れた会議には無い。
    package var outputBookmark: Data?
    package var micLabel: String
    package var options: JobOptions
    /// nil はアプリの標準テンプレートを使用する。選んだファイルか、編集した標準テンプレートの内容だけを保存する。
    package var customTemplate: String?

    package init(output: SavedLocation, micLabel: String, options: JobOptions, customTemplate: String?) {
        outputRoot = output.url
        outputBookmark = output.bookmark
        self.micLabel = micLabel
        self.options = options
        self.customTemplate = customTemplate
    }

    package var output: SavedLocation { SavedLocation(url: outputRoot, bookmark: outputBookmark) }
}
