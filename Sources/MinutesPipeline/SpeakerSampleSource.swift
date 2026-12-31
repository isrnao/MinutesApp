import Foundation
import MinutesCore

/// 試聴する音声の場所（ファイルと、その中の秒）。
package struct SpeakerSampleSource: Sendable, Equatable {
    package var url: URL
    package var start: Double
    package var end: Double
}

extension AnalyzedJob {
    /// 名前付けの画面で、そのラベルの声を試聴する場所。2 本の録音では、相手側の話者は相手側の音声、
    /// マイク側の話者はマイクの音声から取る（ミックスより、ほかの声が混ざりにくい）。
    /// マイク側の区間は `micDelay` だけ後ろへずらしてあるので、マイクのファイルの中の秒に戻す。
    package func sampleSource(for label: String) -> SpeakerSampleSource? {
        switch (spec.audio, plan) {
        case (.single(let url), .single(let diarization)):
            return source(label: label, turns: diarization.turns, url: url, offset: 0)
        case (.dual(let app, let mic, let rawDelay), .bothSides(let remote, let local)):
            let combined = Diarization.mergingTracks(remote: remote, local: local)
            let side = SpeakerKey(encoded: label).side
            let delay = MicDelay.clamped(rawDelay)
            return source(
                label: label, turns: combined.turns, url: side == .local ? mic : app, offset: side == .local ? delay : 0
            )
        case (.dual(let app, _, _), .remoteOnly(let diarization)):
            return source(
                label: sampleLabel(label, side: .remote), turns: diarization.turns, url: app, offset: 0)
        case (.dual(_, let mic, let rawDelay), .localOnly(let diarization)):
            return source(
                label: sampleLabel(label, side: .local), turns: diarization.turns, url: mic,
                offset: MicDelay.clamped(rawDelay))
        default:
            return nil
        }
    }

    private func source(label: String, turns: [Diarization.Turn], url: URL, offset: Double) -> SpeakerSampleSource? {
        guard let turn = SpeakerSample.select(label: label, turns: turns) else { return nil }
        return SpeakerSampleSource(url: url, start: max(0, turn.start - offset), end: max(0, turn.end - offset))
    }

    /// 片側だけの区間は前置きなしで保存してある。正式ラベルと、保存済みの前置きなしの両方で探す。
    private func sampleLabel(_ label: String, side: SpeakerKey.Side) -> String {
        let key = SpeakerKey(encoded: label)
        if key.side == side || key.side == .single { return key.id }
        return label
    }
}
