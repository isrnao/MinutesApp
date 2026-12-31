import Foundation
import MinutesCore
import os

extension JobRunner {
    // MARK: - 名前付けの後

    /// 名前で話者を当てて文字起こしを書き直し、声を覚え、議事録を作って保存する。
    @concurrent package func finish(_ job: AnalyzedJob, decision: NamingDecision?) async -> JobReport {
        let finishStart = ContinuousClock.now
        let output = output(for: job.spec)
        var warnings = job.warnings
        var stageSeconds = job.stageSeconds
        // 保存済みの前置きなしラベルは、片側成功ならその側の正式ラベルにしてから名前と除外に使う。
        let aligned = decision.map(job.plan.aligned)
        let names = aligned?.names ?? [:]

        if let aligned, aligned.confirmedByUser, let combined = job.plan.combined {
            await learnVoices(
                aligned, jobID: job.spec.id, combined: combined,
                echoLabels: job.echo.affected ? job.plan.microphoneLabels(combined.embeddings.keys) : [],
                warnings: &warnings)
        }

        let (transcript, canGenerate) = finalTranscript(
            job, names: names, excluded: aligned?.excluded ?? [], warnings: &warnings)
        var report = JobReport(
            jobID: job.spec.id, name: job.name, state: "done", error: nil, warnings: warnings,
            transcriptPath: job.transcriptPath, protocolPath: nil, echo: job.echo, viability: job.viability,
            stages: stageSeconds, peakFootprintBytes: nil)
        do {
            report.transcriptPath = try output.saveTranscript(transcript, name: job.name).path
        } catch {
            report.warnings.append("Transcript could not be rewritten with speaker names")
        }

        // 録音を出力の録音フォルダへ移す（議事録を作る前）。
        if let recordings = job.spec.recordings {
            for source in recordings.all where FileManager.default.fileExists(atPath: source.path) {
                do {
                    _ = try output.moveRecording(source, as: source.lastPathComponent)
                } catch {
                    report.warnings.append("A recording file could not be moved to the recordings folder")
                }
            }
        }

        // 6. 議事録
        if canGenerate, let writer = deps.writer {
            let minutesStart = ContinuousClock.now
            let signpost = signposter.beginInterval("generatingMinutes")
            var generator = MinutesGenerator(
                writer: writer, template: job.spec.settings?.customTemplate ?? deps.template,
                gate: deps.gate, language: deps.language, timeZone: deps.timeZone, allowsOverlap: deps.allowsOverlap)
            // 用語集は、仕上げのたびに読み直す（名前付けを待つ間に編集した分も効く）。文字起こしのファイルは原文のまま。
            do {
                generator.glossary = try await deps.glossary?.load() ?? []
            } catch {
                report.warnings.append("The glossary could not be read")
            }
            do {
                let (minutes, corrections) = try await generator.generateReviewed(
                    transcript: transcript, meetingStart: job.spec.meetingStart, title: job.spec.title)
                let count = corrections.reduce(0) { $0 + $1.count }
                logger.info("glossary_corrections count=\(count, privacy: .public)")
                stageSeconds.merge(minutes.stageSeconds) { _, value in value }
                if let name = rename(job.spec, from: job.name, minutes: minutes.text, in: output) {
                    report.name = name
                    if report.transcriptPath != nil { report.transcriptPath = output.transcriptURL(name).path }
                }
                report.protocolPath =
                    try output.saveMinutes(minutes.text, transcript: transcript, name: report.name).path
            } catch {
                // 議事録が作れなくても、文字起こしは残して完了にする。
                report.warnings.append(Self.minutesFailedWarning)
                logger.error("minutes_failed job=\(OutputNaming.shortID(job.spec.id), privacy: .public)")
            }
            signposter.endInterval("generatingMinutes", signpost)
            stageSeconds[JobStage.generatingMinutes.rawValue] = Self.seconds(since: minutesStart)
            await record(.generatingMinutes, spec: job.spec, seconds: stageSeconds, audio: 0)
        }
        stageSeconds["processingElapsed"] = (stageSeconds["analysisElapsed"] ?? 0) + Self.seconds(since: finishStart)
        report.stages = stageSeconds
        report.workerPeakBytes = job.workerPeakBytes
        report.peakFootprintBytes = Self.peak(including: job.workerPeakBytes)
        return report
    }

    /// アプリが録った会議に、生成モデルが付けた会議名でファイルの名前を付け直す。変えなければ nil。
    /// コマンド版で取り込んだ会議と、具体的な題名のある会議は、もとの名前のままにする。
    private func rename(_ spec: JobSpec, from old: String, minutes: String, in output: OutputFolder) -> String? {
        guard spec.recordings != nil, MinutesFacts.specificTitle(spec.title) == nil,
            let title = MinutesFacts.title(in: minutes)
        else { return nil }
        let new = OutputNaming.basename(
            generatedTitle: title, start: spec.meetingStart ?? spec.enqueuedAt, id: spec.id, timeZone: deps.timeZone)
        guard new != old else { return nil }
        guard output.rename(old, to: new, title: title, recordings: spec.recordings) else {
            logger.error("output_rename_failed job=\(OutputNaming.shortID(spec.id), privacy: .public)")
            return nil
        }
        return new
    }

    private func finalTranscript(
        _ job: AnalyzedJob, names: [String: String], excluded: Set<String>, warnings: inout [String]
    ) -> (text: String, canGenerate: Bool) {
        var segments = job.segments
        let micLabel = job.spec.settings?.micLabel ?? deps.micLabel
        var note = job.transcriptNote ?? job.viability.transcriptNote
        if let topology = job.plan.topology {
            // 旧版で両側の話者名が同じ場合、片側だけの録音なら保存済みの判定から音源を復元できる。
            if case .dual = job.spec.audio, micLabel == SpeakerLabel.formerOtherSide,
                segments.contains(where: { $0.track == nil })
            {
                switch job.viability {
                case .otherSideOnly, .microphoneExcluded, .microphoneOnly:
                    let track: Track = job.viability.carriesApp ? .remote : .local
                    for i in segments.indices where segments[i].track == nil { segments[i].track = track }
                case .bothSides, .unusable:
                    if !excluded.isEmpty {
                        warnings.append("Legacy transcript lines with ambiguous audio sources were omitted")
                        note = "旧版の録音で音源を区別できないため、除外した話者を含む可能性のある行を省きました。元の録音から再処理してください。"
                    }
                }
            }
            segments = SpeakerAssigner.label(
                segments, topology: topology, names: names, micLabel: micLabel, excluded: excluded)
        }
        // 発言が無いまま頼むと、生成モデルがテンプレートに合わせて架空の議題やタスクを書く。
        let spoken = segments.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return (segments.transcriptText(note: note), spoken)
    }
}
