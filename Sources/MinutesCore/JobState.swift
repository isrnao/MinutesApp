import Foundation

/// ジョブの段階。処理の記録（`stage_timing.jsonl` の `stage`）にも同じ名前で書く。
public enum JobStage: String, Sendable, Codable, CaseIterable {
    case transcribing
    case diarizing
    case generatingProtocol
}

/// ジョブの状態。ありえない状態を作れないよう、状態ごとに要るものだけを持たせる。
public enum JobState: Sendable, Equatable, Codable {
    case waiting
    case transcribing
    case diarizing
    /// 名前付け待ち。ほかのジョブは先へ進める。`since` から `Tuning.namingAutoConfirmAfter` で自動で確定する。
    case awaitingNames(since: Date)
    case writingMinutes
    /// 完了。警告（議事録の作成の失敗を含む）はジョブの側に持つ。
    case done
    case failed(stage: JobStage, reason: String)

    /// 終わった状態か。
    public var isTerminal: Bool {
        switch self {
        case .done, .failed: true
        case .waiting, .transcribing, .diarizing, .awaitingNames, .writingMinutes: false
        }
    }

    /// 分析中は最初からやり直す。分析結果が失われた名前待ち・仕上げも同じ。
    public var resumePoint: JobState { resumePoint(hasAnalysis: true) }

    package func resumePoint(hasAnalysis: Bool) -> JobState {
        switch self {
        case .waiting, .transcribing, .diarizing: .waiting
        case .awaitingNames, .writingMinutes: hasAnalysis ? self : .waiting
        case .done, .failed: self
        }
    }
}

/// 状態を進める出来事。
public enum JobEvent: Sendable, Equatable {
    case start
    case transcribed
    /// 話者分離が終わった。`needsNaming` は、名前付けを人に聞くか（声の特徴が取れたとき）。
    case diarized(needsNaming: Bool, at: Date)
    case namesResolved
    case minutesWritten
    /// 段階が失敗した。文字起こしの失敗はジョブの失敗。それ以外は警告を付けて先へ進む。
    case stageFailed(JobStage, reason: String)
}

public enum JobTransitionError: Error, Equatable {
    case invalid(from: JobState, event: JobEvent)
}

extension JobState {
    /// 状態と出来事から次の状態を決める。ありえない組み合わせはエラー。
    public func applying(_ event: JobEvent) throws(JobTransitionError) -> JobState {
        switch (self, event) {
        case (.waiting, .start):
            return .transcribing
        case (.transcribing, .transcribed):
            return .diarizing
        case (.transcribing, .stageFailed(.transcribing, let reason)):
            return .failed(stage: .transcribing, reason: reason)
        case (.diarizing, .diarized(let needsNaming, let date)):
            return needsNaming ? .awaitingNames(since: date) : .writingMinutes
        case (.diarizing, .stageFailed(.diarizing, _)):
            // 話者分離が失敗しても、名前の無い文字起こしで議事録へ進む。
            return .writingMinutes
        case (.awaitingNames, .namesResolved):
            return .writingMinutes
        case (.writingMinutes, .minutesWritten):
            return .done
        case (.writingMinutes, .stageFailed(.generatingProtocol, _)):
            // 議事録の作成が失敗しても、文字起こしは残して完了にする（警告つき）。
            return .done
        default:
            throw .invalid(from: self, event: event)
        }
    }
}
