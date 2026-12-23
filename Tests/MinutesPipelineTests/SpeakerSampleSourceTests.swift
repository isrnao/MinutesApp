import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

@Suite struct SpeakerSampleSourceTests {
    private let app = URL(fileURLWithPath: "/tmp/x_app.wav")
    private let mic = URL(fileURLWithPath: "/tmp/x_mic.wav")

    private func job(plan: LabelingPlan, micDelay: Double = 1.5) -> AnalyzedJob {
        AnalyzedJob(
            spec: JobSpec(
                title: "x", meetingStart: nil, enqueuedAt: Date(), audio: .dual(app: app, mic: mic, micDelay: micDelay)),
            name: "x", viability: .both, echo: .notMeasured, segments: [], plan: plan, naming: nil, warnings: [],
            stageSeconds: [:], transcriptPath: "/tmp/x.txt")
    }

    @Test func dualTrackUsesEachSideFileAndUndoesMicDelay() {
        // マイク側の区間は、話者分離のあと micDelay（1.5 秒）だけ後ろへずらしてある。
        let plan = LabelingPlan.dualTrack(
            remote: Diarization(turns: [.init(start: 0, end: 4, speaker: "SPEAKER_0")]),
            local: Diarization(turns: [.init(start: 11.5, end: 14.5, speaker: "SPEAKER_0")]))
        let analyzed = job(plan: plan)
        #expect(analyzed.sampleSource(for: "R_SPEAKER_0") == SpeakerSampleSource(url: app, start: 0, end: 4))
        #expect(analyzed.sampleSource(for: "M_SPEAKER_0") == SpeakerSampleSource(url: mic, start: 10, end: 13))
        #expect(analyzed.sampleSource(for: "R_SPEAKER_9") == nil)
    }

    @Test func oneSidedPlansUseThatSide() {
        let local = job(plan: .localOnly(Diarization(turns: [.init(start: 5, end: 8, speaker: "SPEAKER_1")])))
        #expect(local.sampleSource(for: "SPEAKER_1") == SpeakerSampleSource(url: mic, start: 3.5, end: 6.5))
        #expect(job(plan: .none).sampleSource(for: "SPEAKER_0") == nil)
    }
}
