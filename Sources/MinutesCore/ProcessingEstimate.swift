import Foundation

/// 議事録の処理の進み具合の見積もり。
///
/// 段階の中でどこまで進んだかは分からないので、段階ごとにかかる時間を音声の長さから見込み、経過した時間との比で割合を出す。
/// 見込みは `Tuning.expectedStageSeconds` に、この Mac でかかった時間の比（新しい記録の中央値）を掛けたもの。
public struct ProcessingEstimator: Sendable, Equatable {
    /// かかった時間の記録 1 件。
    public struct Sample: Sendable, Equatable {
        public var stage: JobStage
        public var audioSeconds: Double
        public var seconds: Double

        public init(stage: JobStage, audioSeconds: Double, seconds: Double) {
            self.stage = stage
            self.audioSeconds = audioSeconds
            self.seconds = seconds
        }
    }

    /// 段階ごとの、見込みに掛ける比。
    public private(set) var factors: [JobStage: Double] = [:]

    /// - Parameter history: 古いものから順に並んだ記録。
    public init(history: [Sample] = []) {
        for stage in JobStage.allCases {
            let ratios = history.filter { $0.stage == stage }.compactMap { sample -> Double? in
                let ratio = sample.seconds / Self.baseline(stage, audioSeconds: sample.audioSeconds)
                return Tuning.progressCalibrationRange.contains(ratio) ? ratio : nil
            }
            factors[stage] = Self.median(Array(ratios.suffix(Tuning.progressCalibrationSamples))) ?? 1
        }
    }

    /// 段階にかかる見込みの時間（秒）。
    public func expectedSeconds(_ stage: JobStage, audioSeconds: Double) -> Double {
        Self.baseline(stage, audioSeconds: audioSeconds) * (factors[stage] ?? 1)
    }

    /// 今の様子から、進み具合を出す。
    public func progress(_ phase: ProcessingPhase, audioSeconds: Double) -> ProcessingProgress {
        let stages = JobStage.allCases
        let expected = stages.map { expectedSeconds($0, audioSeconds: audioSeconds) }
        let total = expected.reduce(0, +)
        switch phase {
        case .awaitingNames:
            // 名前付けの前の 2 段階が終わったところで止める。人の操作を待つ時間は見込みに入れない。
            let done = expected[0] + expected[1]
            return ProcessingProgress(
                step: nil, percent: Self.percent(done / total), remainingMinutes: nil, overdue: false)
        case .running(let stage, let elapsed):
            let index = stages.firstIndex(of: stage) ?? 0
            let before = expected[..<index].reduce(0, +)
            let after = expected[(index + 1)...].reduce(0, +)
            let current = expected[index]
            let overdue = elapsed > current
            let remaining = max(current - elapsed, 0) + after
            return ProcessingProgress(
                step: stage, percent: Self.percent((before + min(max(elapsed, 0), current)) / total),
                remainingMinutes: overdue ? nil : (remaining < 60 ? 0 : Int((remaining / 60).rounded(.up))),
                overdue: overdue)
        }
    }

    static func baseline(_ stage: JobStage, audioSeconds: Double) -> Double {
        let model = Tuning.expectedStageSeconds(stage)
        return model.base + model.perAudioMinute * max(audioSeconds, 0) / 60
    }

    private static func percent(_ fraction: Double) -> Int {
        min(Int((fraction * 100).rounded(.down)), Tuning.progressPercentCap)
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}

/// 処理中のジョブの様子。
public enum ProcessingPhase: Sendable, Equatable {
    /// `elapsed` は、その段階を始めてからの秒数。
    case running(JobStage, elapsed: Double)
    /// 名前付けを待っている。
    case awaitingNames
}

/// 進み具合の見積もり。画面に出す文は `ProcessingSummary` が作る。
public struct ProcessingProgress: Sendable, Equatable {
    /// 今の段階。名前付けを待っている間は nil。
    public var step: JobStage?
    /// 0〜`Tuning.progressPercentCap`。
    public var percent: Int
    /// 残りの見込み（分、切り上げ）。0 は 1 分未満。見込みを過ぎたときと、名前付けを待っている間は nil。
    public var remainingMinutes: Int?
    /// 今の段階が見込みを過ぎている。
    public var overdue: Bool

    public init(step: JobStage?, percent: Int, remainingMinutes: Int?, overdue: Bool) {
        self.step = step
        self.percent = percent
        self.remainingMinutes = remainingMinutes
        self.overdue = overdue
    }
}
