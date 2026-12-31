import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

@Suite struct SpeakerSampleSourceTests {
    private let app = URL(fileURLWithPath: "/tmp/x_相手側.wav")
    private let mic = URL(fileURLWithPath: "/tmp/x_マイク.wav")

    private func job(plan: LabelingPlan, micDelay: Double = 1.5) -> AnalyzedJob {
        AnalyzedJob(
            spec: JobSpec(
                title: "x", meetingStart: nil, enqueuedAt: Date(), audio: .dual(app: app, mic: mic, micDelay: micDelay)),
            name: "x", viability: .bothSides, echo: .notMeasured, segments: [], plan: plan, naming: nil, warnings: [],
            stageSeconds: [:], transcriptPath: "/tmp/x.txt")
    }

    @Test func dualTrackUsesEachSideFileAndUndoesMicDelay() {
        // マイク側の区間は、話者分離のあと micDelay（1.5 秒）だけ後ろへずらしてある。
        let plan = LabelingPlan.bothSides(
            remote: Diarization(turns: [.init(start: 0, end: 4, speaker: "話者1")]),
            local: Diarization(turns: [.init(start: 11.5, end: 14.5, speaker: "話者1")]))
        let analyzed = job(plan: plan)
        #expect(analyzed.sampleSource(for: "相手側の話者1") == SpeakerSampleSource(url: app, start: 0, end: 4))
        #expect(analyzed.sampleSource(for: "マイク側の話者1") == SpeakerSampleSource(url: mic, start: 10, end: 13))
        #expect(analyzed.sampleSource(for: "相手側の話者10") == nil)
    }

    @Test func oneSidedPlansUseThatSide() {
        let local = job(plan: .localOnly(Diarization(turns: [.init(start: 5, end: 8, speaker: "話者2")])))
        #expect(local.sampleSource(for: "マイク側の話者2") == SpeakerSampleSource(url: mic, start: 3.5, end: 6.5))
        #expect(local.sampleSource(for: "話者2") == SpeakerSampleSource(url: mic, start: 3.5, end: 6.5))
        let remote = job(plan: .remoteOnly(Diarization(turns: [.init(start: 0, end: 4, speaker: "話者1")])))
        #expect(remote.sampleSource(for: "相手側の話者1") == SpeakerSampleSource(url: app, start: 0, end: 4))
        #expect(job(plan: .none).sampleSource(for: "話者1") == nil)
    }
}
