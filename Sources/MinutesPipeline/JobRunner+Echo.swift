import Foundation
import MinutesCore

/// 補正結果は認識と話者分離で共有する。原音に戻す場合もここで決める。
package struct PreparedMicrophone: Sendable {
    package let audio: TrackAudio
    let effect: EchoRemoval?
    /// 除去で下がった音量。除去した音声を使うときだけ。
    let removal: RemovedLevels?
    let warning: String?
    let seconds: Double
}

package typealias MicrophonePreparation = @Sendable () async throws -> PreparedMicrophone

/// マイクの準備中に同じワーカーで相手側を処理できる認識器だけが実装する。
package protocol MicrophonePreparingTranscriber: Transcribing {
    func transcribe(remote: TrackAudio, hints: [String], prepare: @escaping MicrophonePreparation)
        async throws(TranscriptionError) -> (TranscriptionBatch, PreparedMicrophone)
}

extension JobRunner {
    @concurrent static func prepareMicrophone(
        _ mic: TrackAudio, reference: TrackAudio, delay: Double, canceller: any EchoCancelling
    ) async throws -> PreparedMicrophone {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        var audio = mic
        var effect: EchoRemoval?
        var removal: RemovedLevels?
        var warning: String?
        do {
            let result = try canceller.cancel(
                mic: mic.samples, reference: reference.samples, referenceLead: MicDelay.clamped(delay))
            let judged = EchoRemoval(result.windows)
            effect = judged
            if judged == .removed {
                audio = TrackAudio(track: .local, samples: result.samples)
                removal = RemovedLevels(before: mic.samples, after: result.samples)
            } else {
                warning = judged.warning
            }
        } catch EchoFailure.missingModel {
            warning = "エコー除去のモデルが無いため、マイクは元の音声を使いました。"
        } catch {
            warning = "エコー除去に失敗したため、マイクは元の音声を使いました。"
        }
        try Task.checkCancellation()
        return PreparedMicrophone(
            audio: audio, effect: effect, removal: removal, warning: warning, seconds: seconds(since: start))
    }
}
