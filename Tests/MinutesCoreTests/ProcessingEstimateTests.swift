import Testing

@testable import MinutesCore

@Suite struct ProcessingEstimateTests {
    /// 10 分の会議の初期の見込み: 文字起こし 38 秒・話者の分離 14 秒・議事録 85 秒（計 137 秒）。
    private let tenMinutes = 600.0

    @Test func defaultExpectationsGrowWithTheMeeting() {
        let estimator = ProcessingEstimator()
        #expect(estimator.expectedSeconds(.transcribing, audioSeconds: tenMinutes) == 38)
        #expect(estimator.expectedSeconds(.diarizing, audioSeconds: tenMinutes) == 14)
        #expect(estimator.expectedSeconds(.generatingMinutes, audioSeconds: tenMinutes) == 85)
        #expect(estimator.expectedSeconds(.transcribing, audioSeconds: 3600) == 213)
    }

    @Test func reportsStepAndRemainingTime() {
        let estimator = ProcessingEstimator()
        let start = estimator.progress(.running(.transcribing, elapsed: 0), audioSeconds: tenMinutes)
        #expect(start.step == .transcribing)
        #expect(start.remainingMinutes == 3)

        // 議事録の 85 秒のうち 40 秒が過ぎ、残りは 45 秒。
        let writing = estimator.progress(.running(.generatingMinutes, elapsed: 40), audioSeconds: tenMinutes)
        #expect(writing.step == .generatingMinutes)
        #expect(writing.remainingMinutes == 0)
    }

    @Test func overdueHidesTheRemainingTime() {
        let estimator = ProcessingEstimator()
        let late = estimator.progress(.running(.generatingMinutes, elapsed: 200), audioSeconds: tenMinutes)
        #expect(late.remainingMinutes == nil)
        #expect(late.overdue)
        // 後ろの段階が残っていても、残りの時間は出さない。
        let slow = estimator.progress(.running(.transcribing, elapsed: 100), audioSeconds: tenMinutes)
        #expect(slow.remainingMinutes == nil)
        #expect(slow.overdue)
    }

    @Test func namingWaitHoldsTheProgress() {
        let waiting = ProcessingEstimator().progress(.awaitingNames, audioSeconds: tenMinutes)
        #expect(waiting.step == nil)
        #expect(waiting.remainingMinutes == nil)
        #expect(!waiting.overdue)
    }

    @Test func calibratesWithRecentTimesOnThisMac() {
        func sample(_ ratio: Double) -> ProcessingEstimator.Sample {
            .init(stage: .transcribing, audioSeconds: tenMinutes, seconds: 38 * ratio)
        }
        // 前のモデルの遅い記録（見込みの 20 倍）は除き、新しい 5 件の中央値を使う。
        let estimator = ProcessingEstimator(history: [
            sample(20), sample(1), sample(1), sample(3), sample(3), sample(2),
        ])
        #expect(estimator.factors[.transcribing] == 2)
        #expect(estimator.factors[.diarizing] == 1)
        #expect(estimator.expectedSeconds(.transcribing, audioSeconds: tenMinutes) == 76)
        // 件数が偶数なら、真ん中の 2 つの平均。
        let even = ProcessingEstimator(history: [sample(1), sample(2)])
        #expect(even.factors[.transcribing] == 1.5)
    }
}
