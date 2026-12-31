import Foundation
import MinutesCore
import os

/// 1 件のジョブを処理する。名前付けの前（`analyze`）と後（`finish`）に分ける。
/// アプリは、名前付けを待つ間 `AnalyzedJob` を保存して、ほかのジョブを進める。
package struct JobRunner: Sendable {
    var deps: PipelineDependencies
    let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "pipeline")
    let signposter = OSSignposter(subsystem: AppIdentity.bundleIdentifier, category: "stages")

    package init(dependencies: PipelineDependencies) {
        self.deps = dependencies
    }

    package enum Failure: Error, Sendable, Equatable {
        case audioUnreadable
        case noUsableAudio
        case transcription(TranscriptionError)
        /// 渡した音声が、すべて文字起こしできなかった。
        case nothingTranscribed
        case transcriptNotSaved
        case cancelled

        package var message: String {
            switch self {
            case .audioUnreadable: "録音のファイルを読み込めませんでした。"
            case .noUsableAudio: "録音に、文字起こしに使える長さの音声がありませんでした。"
            case .transcription(.modelMissing): "文字起こしのモデルが見つかりませんでした。"
            case .transcription(.modelLoadFailed): "文字起こしを続けられなくなりました。"
            case .transcription(.trackFailed), .nothingTranscribed: "音声を文字起こしできませんでした。"
            case .transcriptNotSaved: "文字起こしを保存先に書き込めませんでした。"
            case .transcription(.cancelled), .cancelled: "処理を取り消しました。"
            }
        }
    }

    /// コマンド版: 分析して、名前を決めて、仕上げる。
    @concurrent package func run(_ spec: JobSpec, naming: any NamingResolver) async -> JobReport {
        switch await analyze(spec) {
        case .failure(let failure):
            return failedReport(spec, failure)
        case .success(let analyzed):
            var decision: NamingDecision?
            if let request = analyzed.naming { decision = await naming.resolve(request) }
            return await finish(analyzed, decision: decision)
        }
    }

    // MARK: - 名前付けの前

    /// 音声を読み、文字起こしと話者分離と照合をして、下書きを保存する。
    /// - Parameter onStage: 段階が変わったときに呼ぶ（画面の表示とジョブの状態のため）。
    @concurrent package func analyze(
        _ spec: JobSpec,
        onStage: @Sendable (JobStage) async -> Void = { _ in }
    ) async -> Result<AnalyzedJob, Failure> {
        let name = spec.basename(timeZone: deps.timeZone)
        let output = output(for: spec)
        var warnings = spec.recordingWarnings ?? []
        var stageSeconds: [String: Double] = [:]

        // 1〜3. 音声・中身とエコーの判定・文字起こし（transcribing の段階）
        let transcribeStart = ContinuousClock.now
        let signpost = signposter.beginInterval("transcribing")
        let options = spec.settings?.options ?? deps.jobOptions()
        var loaded: LoadedAudio
        do {
            loaded = try loadAudio(
                spec.audio, includeMicrophone: options.includeMicrophone, allowMissingTrack: spec.recordings != nil)
        } catch {
            signposter.endInterval("transcribing", signpost)
            return .failure(.audioUnreadable)
        }
        stageSeconds["audioLoad"] = Self.seconds(since: transcribeStart)
        if let warning = loaded.viability.warning { warnings.append(warning) }
        let audioDuration = loaded.duration
        let echoCheckStart = ContinuousClock.now
        var echo = measureEcho(loaded)
        stageSeconds["echoCheck"] = Self.seconds(since: echoCheckStart)
        var tracks = loaded.tracks
        // 参照を1つにし、エコー除去後の古いマイク波形を保持しない。
        loaded.tracks = []
        var workerPeak: UInt64?
        let transcribed: [Track: [TranscriptSegment]]
        let losses: [TranscriptionLoss]
        do {
            (transcribed, tracks, losses) = try await transcribe(
                tracks, delay: loaded.micDelay, echo: &echo,
                warnings: &warnings, stages: &stageSeconds,
                workerPeak: &workerPeak)
        } catch {
            signposter.endInterval("transcribing", signpost)
            return .failure(error)
        }
        signposter.endInterval("transcribing", signpost)
        // 見積もりは transcribing と echoCancelling の和を使う。重複時間も一度だけ数える。
        let elapsed = Self.seconds(since: transcribeStart)
        if let seconds = stageSeconds[EchoReport.stageName] {
            await record(stageName: EchoReport.stageName, spec: spec, seconds: seconds, audio: audioDuration)
        }
        stageSeconds[JobStage.transcribing.rawValue] =
            max(0, elapsed - (stageSeconds[EchoReport.stageName] ?? 0))
        await record(.transcribing, spec: spec, seconds: stageSeconds, audio: audioDuration, workerPeak: workerPeak)

        let segments = merge(transcribed, micDelay: loaded.micDelay, micLabel: spec.settings?.micLabel ?? deps.micLabel)
        let notes = [loaded.viability.transcriptNote].compactMap(\.self) + losses.map(\.transcriptNote)
        let note = notes.isEmpty ? nil : notes.joined(separator: "\n")
        let transcriptURL: URL
        do {
            // 話者分離の途中で止まっても、名前の無い文字起こしが残るよう、ここで下書きを保存する。
            transcriptURL = try output.saveTranscript(segments.transcriptText(note: note), name: name)
        } catch {
            return .failure(.transcriptNotSaved)
        }

        // 4〜5. 話者分離・声の特徴・照合
        await onStage(.diarizing)
        let diarizeStart = ContinuousClock.now
        let diarizeSignpost = signposter.beginInterval("diarizing")
        let diarizable = tracks.filter { transcribed[$0.track] != nil }
        let plan: LabelingPlan
        do {
            plan = try await diarize(
                diarizable, micDelay: loaded.micDelay, stages: &stageSeconds, warnings: &warnings)
        } catch {
            signposter.endInterval("diarizing", diarizeSignpost)
            return .failure(error)
        }
        let naming = await namingRequest(for: plan, jobID: spec.id, ownName: options.ownName, warnings: &warnings)
        signposter.endInterval("diarizing", diarizeSignpost)
        stageSeconds[JobStage.diarizing.rawValue] = Self.seconds(since: diarizeStart)
        await record(.diarizing, spec: spec, seconds: stageSeconds, audio: audioDuration)

        stageSeconds["analysisElapsed"] = Self.seconds(since: transcribeStart)
        return .success(
            AnalyzedJob(
                spec: spec, name: name, viability: loaded.viability, echo: echo, segments: segments, plan: plan,
                naming: naming, warnings: warnings, stageSeconds: stageSeconds, transcriptPath: transcriptURL.path,
                workerPeakBytes: workerPeak, transcriptNote: note))
    }

    /// 保存先が使えなくなったときの退避先。動いているキューは作り直さず、今選ばれている場所へ替える。
    package mutating func setFallbackOutput(_ root: URL) {
        deps.output = OutputFolder(root: root)
    }

    /// 会議を順番待ちに入れたときの保存先。会議ごとの設定が無いコマンド版では、起動時に指定した場所。
    /// 待っている間に消されて使えなくなったら、結果を失わないよう、今選ばれている保存先（`deps.output`）に書く。
    func output(for spec: JobSpec) -> OutputFolder {
        guard let folder = spec.settings?.output.opened(), folder.isUsable else { return deps.output }
        return OutputFolder(root: folder.url)
    }

    func failedReport(_ spec: JobSpec, _ failure: Failure) -> JobReport {
        JobReport(
            jobID: spec.id, name: spec.basename(timeZone: deps.timeZone), state: .error,
            error: String(describing: failure), failureMessage: failure.message,
            warnings: spec.recordingWarnings ?? [], transcriptPath: nil, protocolPath: nil, echo: .notMeasured,
            viability: nil, stages: [:], peakFootprintBytes: ProcessMemory.snapshot()?.peak)
    }

}
