import Foundation
import MinutesCore

/// ジョブの処理に要る部品。組み立てるのは、コマンド版とアプリの起動時の 1 か所だけ。
package struct PipelineDependencies: Sendable {
    package var audio: any AudioLoading
    package var transcriber: any Transcribing
    package var transcriptionEngine: String
    package var diarizer: any Diarizing
    package var writer: (any MinutesWriting)?
    package var speakers: VoiceStore
    package var timing: ProcessingTimeLog
    package var output: OutputFolder
    package var gate: HeavyWorkGate
    /// 議事録のテンプレート（`templates/ja_v4.md` の中身）。
    package var template: String
    package var language: String
    /// マイク側の話者名（既定は `Me`）。
    package var micLabel: String
    package var timeZone: TimeZone
    package var now: @Sendable () -> Date
    /// エコー除去（LocalVQE）のモデル。nil ならエコー除去をしない。
    package var echoCanceller: (any EchoCancelling)?
    /// 用語集。nil なら用語の確認をしない。
    package var glossary: GlossaryStore?
    /// ジョブのたびに読む設定（アプリで変えた設定が、次の会議から効くように）。
    package var jobOptions: @Sendable () -> JobOptions
    /// モデルの排他権を得てから、各工程の開始直前に確認する。
    /// @concurrent を明示する。省くと Swift 6.2 では、macOS 14 が読めない型の表記がアプリに入る。
    package var underMemoryPressure: @concurrent @Sendable () async -> Bool = { false }
    package var isRecording: @concurrent @Sendable () async -> Bool = { false }

    package func allowsOverlap() async -> Bool {
        guard !Task.isCancelled, !(await underMemoryPressure()) else { return false }
        return !(await isRecording())
    }

    package init(
        audio: any AudioLoading,
        transcriber: any Transcribing,
        transcriptionEngine: String = "unknown",
        diarizer: any Diarizing,
        writer: (any MinutesWriting)?,
        speakers: VoiceStore,
        timing: ProcessingTimeLog,
        output: OutputFolder,
        gate: HeavyWorkGate,
        template: String,
        language: String = "Japanese",
        micLabel: String = SpeakerLabel.ownSide,
        timeZone: TimeZone = .autoupdatingCurrent,
        now: @escaping @Sendable () -> Date = { Date() },
        echoCanceller: (any EchoCancelling)? = nil,
        glossary: GlossaryStore? = nil,
        jobOptions: @escaping @Sendable () -> JobOptions = { JobOptions() }
    ) {
        self.audio = audio
        self.transcriber = transcriber
        self.transcriptionEngine = transcriptionEngine
        self.diarizer = diarizer
        self.writer = writer
        self.speakers = speakers
        self.timing = timing
        self.output = output
        self.gate = gate
        self.template = template
        self.language = language
        self.micLabel = micLabel
        self.timeZone = timeZone
        self.now = now
        self.echoCanceller = echoCanceller
        self.glossary = glossary
        self.jobOptions = jobOptions
    }
}

/// ジョブのたびに読む設定。
package struct JobOptions: Sendable, Equatable, Codable {
    /// マイク側を文字起こしするか。聞くだけの会議では切る（マイクに入ったまわりの声を議事録に入れない）。
    package var includeMicrophone: Bool
    /// 自分の名前（声を覚えていれば、マイク側で自分の声に当たらない話者を「議事録から外す」の案にする）。
    package var ownName: String?

    package init(includeMicrophone: Bool = true, ownName: String? = nil) {
        self.includeMicrophone = includeMicrophone
        self.ownName = ownName
    }
}
