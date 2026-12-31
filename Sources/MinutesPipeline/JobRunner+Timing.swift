import Foundation
import MinutesCore

extension JobRunner {
    // 独立したプロセスのピークは合算せず、大きい方を記録する。
    static func peak(including child: UInt64?) -> UInt64? {
        [ProcessMemory.snapshot()?.peak, child].compactMap { $0 }.max()
    }

    func record(
        _ stage: JobStage, spec: JobSpec, seconds: [String: Double], audio: Double, workerPeak: UInt64? = nil
    ) async {
        let keys: [String]
        switch stage {
        case .transcribing:
            keys = [
                "audioLoad", "echoCheck", "asrLoad", "asrWait", "asrInference", "asrPostprocess", "recognition",
                "echoOverlap", "asrMicrophoneWait",
            ]
        case .diarizing: keys = ["diarizationWait", "nemotronLoad", "nemotronInference", "voiceEmbeddings"]
        case .generatingMinutes: keys = WrittenMinutes.timingKeys
        }
        let details = seconds.filter { keys.contains($0.key) }
        await record(
            stageName: stage.rawValue, spec: spec, seconds: seconds[stage.rawValue] ?? 0, audio: audio,
            workerPeak: workerPeak, details: details.isEmpty ? nil : details)
    }

    func record(
        stageName: String, spec: JobSpec, seconds: Double, audio: Double, workerPeak: UInt64? = nil,
        details: [String: Double]? = nil
    )
        async
    {
        await deps.timing.append(
            ProcessingTimeLog.Entry(
                ts: ISO8601DateFormatter().string(from: deps.now()), jobID: spec.id.uuidString, stage: stageName,
                wallClockSeconds: seconds, audioSeconds: audio, engine: deps.transcriptionEngine,
                diarizerMode: "nemotron", peakFootprintBytes: Self.peak(including: workerPeak),
                workerPeakBytes: workerPeak, detailSeconds: details))
    }

    static func seconds(since start: ContinuousClock.Instant) -> Double {
        (ContinuousClock.now - start).inSeconds
    }
}
