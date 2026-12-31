import Foundation
import MinutesCore
import os

extension JobRunner {
    typealias TrackSegments = [Track: [TranscriptSegment]]

    private struct Recognition: Sendable {
        let batch: TranscriptionBatch
        let microphone: PreparedMicrophone?
        let overlap: Bool
    }

    private func recognize(_ tracks: [TrackAudio], delay: Double, removeEcho: Bool, overlap: Bool, hints: [String])
        async throws -> Recognition
    {
        let engine = deps.transcriber
        guard removeEcho, let canceller = deps.echoCanceller,
            let remote = tracks.first(where: { $0.track == .remote }),
            let mic = tracks.first(where: { $0.track == .local })
        else {
            let batch = try await engine.transcribeMeasured(tracks, hints: hints)
            return Recognition(batch: batch, microphone: nil, overlap: false)
        }

        let prepare: MicrophonePreparation = {
            try await Self.prepareMicrophone(mic, reference: remote, delay: delay, canceller: canceller)
        }
        if overlap, let staged = engine as? any MicrophonePreparingTranscriber {
            let (batch, microphone) = try await staged.transcribe(remote: remote, hints: hints, prepare: prepare)
            return Recognition(batch: batch, microphone: microphone, overlap: true)
        }
        let microphone = try await prepare()
        let batch = try await engine.transcribeMeasured([remote, microphone.audio], hints: hints)
        return Recognition(batch: batch, microphone: microphone, overlap: false)
    }

    /// 用語集を読めなければ、ヒントなしで続ける。利用者への警告は、議事録を作るときに出す。
    private func transcriptionHints() async -> [String] {
        guard let glossary = deps.glossary, let entries = try? await glossary.load() else { return [] }
        let hints = GlossaryEntry.transcriptionHints(entries)
        logger.info("transcription_hints count=\(hints.count, privacy: .public)")
        return hints
    }

    func transcribe(
        _ tracks: [TrackAudio], delay: Double, echo: inout EchoReport,
        warnings: inout [MeetingWarning], stages: inout [String: Double], workerPeak: inout UInt64?
    ) async throws(Failure) -> (segments: TrackSegments, tracks: [TrackAudio], losses: [TranscriptionLoss]) {
        guard !tracks.isEmpty else { throw .noUsableAudio }
        let removeEcho = echo.affected
        let hints = await transcriptionHints()
        var finalTracks = tracks
        var removal: RemovedLevels?
        let results: [Track: Result<[TranscriptSegment], TranscriptionError>]
        let gaps: [Track: [Range<Double>]]
        do {
            let requested = ContinuousClock.now
            let (wait, recognition) = try await deps.gate.withPermit(.transcriptionModel) {
                let wait = ContinuousClock.now - requested
                let canOverlap = removeEcho ? await deps.allowsOverlap() : false
                try Task.checkCancellation()
                let result = try await recognize(
                    tracks, delay: delay, removeEcho: removeEcho, overlap: canOverlap, hints: hints)
                return (wait, result)
            }
            try Task.checkCancellation()
            let batch = recognition.batch
            var recognitionTime = Self.seconds(since: requested)
            if let mic = recognition.microphone {
                finalTracks = tracks.map { $0.track == .local ? mic.audio : $0 }
                echo.cancellation = mic.effect?.rawValue
                echo.removed = mic.effect == .removed
                removal = mic.removal
                if let warning = mic.warning { warnings.append(warning) }
                stages[EchoReport.stageName] = mic.seconds
                if recognition.overlap {
                    let waiting = batch.timings?.microphoneWait?.inSeconds ?? 0
                    stages["asrMicrophoneWait"] = waiting
                    stages["echoOverlap"] = max(0, mic.seconds - waiting)
                    recognitionTime -= waiting
                } else {
                    recognitionTime -= mic.seconds
                }
            }
            stages["recognition"] = max(0, recognitionTime)
            results = batch.results
            gaps = batch.gaps
            stages["asrWait"] = wait.inSeconds
            if let timings = batch.timings {
                workerPeak = timings.workerPeakBytes
                stages["asrLoad"] = timings.load.inSeconds
                stages["asrInference"] = timings.inference.inSeconds
                stages["asrPostprocess"] = timings.postprocessing.inSeconds
            }
        } catch TranscriptionError.cancelled {
            throw .cancelled
        } catch is CancellationError {
            throw .cancelled
        } catch let error as TranscriptionError {
            throw .transcription(error)
        } catch {
            throw .transcription(.modelLoadFailed(String(describing: error)))
        }
        var segments: [Track: [TranscriptSegment]] = [:]
        var losses: [TranscriptionLoss] = []
        for track in tracks.map(\.track) {
            switch results[track] {
            case .success(let lines)?:
                segments[track] = lines
                if let ranges = gaps[track], !ranges.isEmpty {
                    // マイク側は、行と同じく会議の時刻に合わせる。
                    let shift = track == .local ? delay : 0
                    losses.append(
                        .part(track, ranges.map { max(0, $0.lowerBound + shift)..<max(0, $0.upperBound + shift) }))
                }
            case .failure(.cancelled)?:
                throw .cancelled
            case .failure?, nil:
                // 片方が失敗したら、その音声だけを外して続ける。
                losses.append(.whole(track))
            }
        }
        warnings += losses.map(\.warning)
        guard !segments.isEmpty else { throw .nothingTranscribed }
        if let remote = segments[.remote], let local = segments[.local] {
            let (kept, echoed) = EchoedLines(remote: remote, micDelay: delay, removal: removal).split(local)
            if !echoed.isEmpty {
                segments[.local] = kept
                // 話者分離でも、回り込んだ声を別の話者に数えない。
                finalTracks = finalTracks.map { $0.track == .local ? $0.silenced(during: echoed) : $0 }
                logger.info("echoed_lines count=\(echoed.count, privacy: .public)")
            }
        }
        return (segments, finalTracks, losses)
    }

    func merge(_ transcribed: [Track: [TranscriptSegment]], micDelay: Double, micLabel: String)
        -> [TranscriptSegment]
    {
        if let single = transcribed[.single] { return single }
        return SpeakerAssigner.mergeTracks(
            remote: transcribed[.remote] ?? [], local: transcribed[.local] ?? [], micDelay: micDelay,
            micLabel: micLabel)
    }
}
