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
    /// 録音時の定型の警告。以前の保存形式では nil。
    package var recordingWarnings: [String]?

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

/// 録音の途中で残す警告。メニューは件数だけでなく、この文を出す。
package enum RecordingWarning {
    package static let meetingAudioRebuildFailed = "Meeting app recording could not be restarted"
    package static let microphoneRebuildFailed = "Microphone recording could not be restarted"

    package static func menuMessages(in warnings: [String]) -> [String] {
        var messages: [String] = []
        if warnings.contains(meetingAudioRebuildFailed) {
            messages.append("相手側の録音を途中で再開できませんでした")
        }
        if warnings.contains(microphoneRebuildFailed) {
            messages.append("マイクの録音を途中で再開できませんでした")
        }
        return messages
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
        case .bothSides: Set(labels.filter { SpeakerKey(encoded: $0).side == .local })
        case .localOnly:
            // 正式ラベルは前置き付き。保存済みの前置きなしもマイク側として扱う。
            Set(
                labels.filter {
                    let side = SpeakerKey(encoded: $0).side
                    return side == .local || side == .single
                })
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

    /// 旧ラベルを今の呼び方に直し、2 本で片側だけ成功したときの前置きなしの番号を、その側の正式ラベルにする。
    /// 両側成功では、前置きなしの同じ番号をどちらかの側へ寄せない。人の名前は変えない。
    func officialLabel(_ label: String) -> String {
        let current = SpeakerLabel.current(label)
        let key = SpeakerKey(encoded: current)
        guard key.side == .single, key.id.wholeMatch(of: /話者\d+/) != nil else { return current }
        switch self {
        case .remoteOnly: return SpeakerKey(side: .remote, id: key.id).encoded
        case .localOnly: return SpeakerKey(side: .local, id: key.id).encoded
        case .single, .bothSides, .none: return current
        }
    }

    /// すでに正式な前置き付きがあるときは、前置きなしから寄せた値で上書きしない。
    func alignedTable<Value>(_ table: [String: Value]) -> [String: Value] {
        var result: [String: Value] = [:]
        for (label, value) in table {
            let official = officialLabel(label)
            if official == SpeakerLabel.current(label) { result[official] = value }
        }
        for (label, value) in table {
            let official = officialLabel(label)
            if result[official] == nil { result[official] = value }
        }
        return result
    }

    func alignedLabels(_ labels: some Sequence<String>) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for label in labels {
            let official = officialLabel(label)
            if seen.insert(official).inserted { result.append(official) }
        }
        return result
    }

    func aligned(_ request: NamingRequest) -> NamingRequest {
        NamingRequest(
            jobID: request.jobID,
            labels: alignedLabels(request.labels),
            matches: alignedTable(request.matches).mapValues { match in
                guard !match.isMatched else { return match }
                var match = match
                match.assignedName = officialLabel(match.assignedName)
                return match
            },
            speakingTimes: alignedTable(request.speakingTimes),
            suggestedExclusions: Set(alignedLabels(request.suggestedExclusions)))
    }

    func aligned(_ decision: NamingDecision) -> NamingDecision {
        var names: [String: String] = [:]
        func take(_ label: String, _ name: String, overwrite: Bool) {
            let official = officialLabel(label)
            guard overwrite || names[official] == nil else { return }
            // 名前を付けなかったラベルは、名前がラベルと同じ。正式ラベルへそろえる。
            names[official] =
                name == label || name == SpeakerLabel.current(label) ? officialLabel(name) : name
        }
        for (label, name) in decision.names where officialLabel(label) == SpeakerLabel.current(label) {
            take(label, name, overwrite: true)
        }
        for (label, name) in decision.names where officialLabel(label) != SpeakerLabel.current(label) {
            take(label, name, overwrite: false)
        }
        return NamingDecision(
            names: names,
            confirmedByUser: decision.confirmedByUser,
            excluded: Set(alignedLabels(decision.excluded)))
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
    package var warnings: [String]
    package var stageSeconds: [String: Double]
    package var transcriptPath: String
    package var workerPeakBytes: UInt64? = nil
    /// 文字起こしの先頭に置く注記。無いか、以前の保存形式なら nil。
    package var transcriptNote: String? = nil
}

extension AnalyzedJob {
    private enum CodingKeys: String, CodingKey {
        case spec, name, viability, echo, segments, plan, naming, warnings, stageSeconds, transcriptPath,
            workerPeakBytes, transcriptNote
    }

    /// 片側だけ話者分離できた保存済みの依頼は、前置きなしの番号をその側の正式ラベルにする。
    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            spec: try container.decode(JobSpec.self, forKey: .spec),
            name: try container.decode(String.self, forKey: .name),
            viability: try container.decode(UsableTracks.self, forKey: .viability),
            echo: try container.decode(EchoReport.self, forKey: .echo),
            segments: try container.decode([TranscriptSegment].self, forKey: .segments),
            plan: try container.decode(LabelingPlan.self, forKey: .plan),
            naming: try container.decodeIfPresent(NamingRequest.self, forKey: .naming),
            warnings: try container.decode([String].self, forKey: .warnings),
            stageSeconds: try container.decode([String: Double].self, forKey: .stageSeconds),
            transcriptPath: try container.decode(String.self, forKey: .transcriptPath),
            workerPeakBytes: try container.decodeIfPresent(UInt64.self, forKey: .workerPeakBytes),
            transcriptNote: try container.decodeIfPresent(String.self, forKey: .transcriptNote))
        if let naming { self.naming = plan.aligned(naming) }
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(spec, forKey: .spec)
        try container.encode(name, forKey: .name)
        try container.encode(viability, forKey: .viability)
        try container.encode(echo, forKey: .echo)
        try container.encode(segments, forKey: .segments)
        try container.encode(plan, forKey: .plan)
        try container.encodeIfPresent(naming, forKey: .naming)
        try container.encode(warnings, forKey: .warnings)
        try container.encode(stageSeconds, forKey: .stageSeconds)
        try container.encode(transcriptPath, forKey: .transcriptPath)
        try container.encodeIfPresent(workerPeakBytes, forKey: .workerPeakBytes)
        try container.encodeIfPresent(transcriptNote, forKey: .transcriptNote)
    }
}

/// 終わったジョブの記録（会議名は入れない）。
package struct JobReport: Sendable, Codable, Equatable {
    package var jobID: UUID
    package var name: String
    /// `done` か `error`。
    package var state: String
    package var error: String?
    package var warnings: [String]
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
