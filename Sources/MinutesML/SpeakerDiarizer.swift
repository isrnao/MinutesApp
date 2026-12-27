import CoreML
import FluidAudio
import Foundation
import MinutesCore
import os

/// Nemotron 3 の話者分離と、CAM++・WeSpeaker の声の特徴。
///
/// - Nemotron 3 は `Nemotron3Models.load(config:directory:)` だけで読む。`loadFromHuggingFace` は、
///   モデルのフォルダに版の目印を書き、目印が違えばフォルダごと消し、欠けていれば取得するので使わない。
/// - モデルは `diarize` の呼び出しの中でだけ持ち、終わったら手放す（常駐中はモデルを持たない）。
/// - 計算先はGPU。M1 Pro では Neural Engine 向けの
///   コンパイルに 72〜109 秒かかり、キャッシュも残らないため使わない（話者の一致は同じ。2026-12-14）。
/// - `Nemotron3Diarizer`・`Nemotron3Models`・`DiarizerTimeline` は Sendable ではなく、スレッドに対して安全でもないので、
///   この actor の外に出さない。
public actor SpeakerDiarizer: Diarizing {
    private let locations: ModelLocations
    private let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "diarization")

    public init(locations: ModelLocations) {
        self.locations = locations
    }

    public func diarize(_ tracks: [TrackAudio]) async throws(DiarizationError)
        -> [Track: Result<Diarization, DiarizationError>]
    {
        try await diarizeMeasured(tracks).results
    }

    public func diarizeMeasured(_ tracks: [TrackAudio]) async throws(DiarizationError) -> DiarizationBatch {
        var timings = DiarizationBatch.Timings()
        let missing = locations.missingNemotronFiles()
        guard missing.isEmpty else { throw .modelMissing(missing) }
        guard !Task.isCancelled else { throw .cancelled }

        var frames: [Track: Result<NemotronDiarizer.Frames, DiarizationError>] = [:]
        do {
            // Nemotron 3 を読み、音声を 1 本ずつ流す。ここを抜けるとモデルは手放される。
            let start = ContinuousClock.now
            let diarizer = try await NemotronDiarizer.load(
                directory: locations.nemotronDirectory, computeUnits: .cpuAndGPU)
            let loaded = ContinuousClock.now
            timings.load = loaded - start
            for audio in tracks {
                guard !Task.isCancelled else { throw DiarizationError.cancelled }
                frames[audio.track] = diarizer.run(audio.samples, logger: logger)
            }
            timings.inference = ContinuousClock.now - loaded
        } catch let error as DiarizationError {
            throw error
        } catch {
            throw .modelLoadFailed(String(describing: type(of: error)))
        }

        let start = ContinuousClock.now
        let (embeddings, voice) = await voiceEmbeddings(for: tracks, frames: frames)
        timings.embeddings = ContinuousClock.now - start
        timings.voice = voice
        var results: [Track: Result<Diarization, DiarizationError>] = [:]
        for (track, result) in frames {
            results[track] = result.map { frames in
                var diarization = frames.diarization
                diarization.embeddings = embeddings[track] ?? [:]
                return diarization
            }
        }
        return DiarizationBatch(results: results, timings: timings)
    }

    /// 声の特徴。モデルが無いか読めなければ、声の無い結果にして続ける（名前の自動の当てはめだけが止まる）。
    private func voiceEmbeddings(
        for tracks: [TrackAudio],
        frames: [Track: Result<NemotronDiarizer.Frames, DiarizationError>]
    ) async -> (embeddings: [Track: [String: [Float]]], timings: DiarizationBatch.Voice?) {
        guard locations.hasVoiceModel else {
            logger.error("voice_model_unavailable reason=missing")
            return ([:], nil)
        }
        let embedder: VoiceEmbedder
        do {
            embedder = try await VoiceEmbedder.load(from: locations.voiceModel)
        } catch {
            logger.error("voice_model_unavailable reason=load_failed")
            return ([:], nil)
        }
        var result: [Track: [String: [Float]]] = [:]
        for audio in tracks {
            guard case .success(let trackFrames)? = frames[audio.track] else { continue }
            do {
                result[audio.track] = try embedder.speakerEmbeddings(
                    audio: audio.samples, activity: trackFrames.activity)
            } catch {
                logger.error("voice_embedding_failed track=\(audio.track.rawValue, privacy: .public)")
            }
        }
        return (result, embedder.measured)
    }
}

/// Nemotron 3（fast128）を 1 回読み込んで使う入れ物。actor（`SpeakerDiarizer`）の中でだけ使う。
final class NemotronDiarizer {
    /// モデルの置き場所の中での位置（公開元の置き方のまま読む）。
    static let modelFileName = "monolithic/v2/Nemotron3Diarizer_fast128.mlmodelc"
    /// 1 回に流し込む長さ（60 秒）。
    static let feedSamples = 60 * ModelAudio.sampleRate

    /// 話者分離の結果と、声の特徴の計算に使う、枠ごとの話者の確率。
    struct Frames: Sendable {
        var diarization: Diarization
        var activity: SpeakerActivity
    }

    private let diarizer: Nemotron3Diarizer
    private let config: Nemotron3Config

    private init(diarizer: Nemotron3Diarizer, config: Nemotron3Config) {
        self.diarizer = diarizer
        self.config = config
    }

    /// 計算先は呼び出し側が決める（GPU の `.cpuAndGPU`）。
    static func load(directory: URL, computeUnits: MLComputeUnits) async throws -> NemotronDiarizer {
        var config = Nemotron3Config.fast128
        config.modelFileName = modelFileName
        let models = try await Nemotron3Models.load(
            config: config, directory: directory, computeUnits: computeUnits)
        return NemotronDiarizer(diarizer: Nemotron3Diarizer(config: config, models: models), config: config)
    }

    /// 区間の作り方（話者 8・枠 0.01 秒・onset 0.5・minDurationOn 0.2・minDurationOff 0）。
    private var timelineConfig: DiarizerTimelineConfig {
        DiarizerTimelineConfig(
            numSpeakers: config.numSpeakers,
            frameDurationSeconds: config.outputFrameSeconds,
            onsetPadSeconds: 0,
            offsetPadSeconds: 0,
            minDurationOn: 0.2,
            minDurationOff: 0
        )
    }

    func run(_ samples: [Float], logger: Logger) -> Result<Frames, DiarizationError> {
        do {
            diarizer.reset()
            let timeline = DiarizerTimeline(config: timelineConfig)
            var offset = 0
            while offset < samples.count {
                try Task.checkCancellation()
                let end = min(offset + Self.feedSamples, samples.count)
                // FluidAudio が配列を求めるので、ここだけ写す（60 秒ずつ）。
                diarizer.appendAudio(Array(samples[offset..<end]))
                try append(diarizer.processBufferedAudio(), to: timeline)
                offset = end
            }
            try append(diarizer.finishStream(), to: timeline)
            timeline.finalize()
            return .success(Frames(diarization: Self.diarization(from: timeline), activity: activity(from: timeline)))
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            logger.error("nemotron_failed")
            return .failure(.trackFailed(String(describing: type(of: error))))
        }
    }

    private func append(_ results: [Nemotron3ChunkResult], to timeline: DiarizerTimeline) throws {
        for result in results where result.frameCount > 0 {
            try timeline.addPredictions(finalizedPredictions: result.probabilities, tentativePredictions: [])
        }
    }

    private func activity(from timeline: DiarizerTimeline) -> SpeakerActivity {
        SpeakerActivity(
            predictions: timeline.finalizedPredictions,
            speakerCount: timeline.config.numSpeakers,
            frameSeconds: timeline.config.frameDurationSeconds,
            onsetThreshold: timeline.config.onsetThreshold
        )
    }

    /// 区間を作る。ラベルは `SPEAKER_<番号>`。
    static func diarization(from timeline: DiarizerTimeline) -> Diarization {
        let unsorted = timeline.speakers.sorted { $0.key < $1.key }.flatMap { index, speaker in
            let label = (speaker.name ?? "Speaker \(index)").replacingOccurrences(of: "Speaker ", with: "SPEAKER_")
            return speaker.finalizedSegments.map {
                Diarization.Turn(start: Double($0.startTime), end: Double($0.endTime), speaker: label)
            }
        }
        let turns = unsorted.enumerated()
            .sorted {
                $0.element.start != $1.element.start ? $0.element.start < $1.element.start : $0.offset < $1.offset
            }
            .map(\.element)
        var speakingTimes: [String: Double] = [:]
        for turn in turns { speakingTimes[turn.speaker, default: 0] += turn.end - turn.start }
        return Diarization(turns: turns, speakingTimes: speakingTimes)
    }
}
