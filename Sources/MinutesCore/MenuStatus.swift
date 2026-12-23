import Foundation

/// メニューの「処理」と「話者の確認」に出す文。状態だけから決める。
///
/// 待てば進むときは短い状態文、操作が要るときはボタンの名前を出す。割合・棒・段階の番号は出さない。
package struct ProcessingSummary: Sendable, Equatable {
    /// 話者の確認を開くボタンの名前。待っている会議が無ければ nil。
    package var namingTitle: String?
    /// 選べない状態の文。ふだんは 1 行。
    package var lines: [String]

    /// - Parameters:
    ///   - progress: 動いているジョブの進み具合。話者の確認を待っているだけのときは無いものとして扱う。
    ///   - queued: 順番を待っている数。話者の確認を待つ会議は含めない。
    ///   - awaitingNames: 話者の確認を待っている会議の数。
    ///   - busy: 段階がまだ分からないが、処理は残っている。
    package init(progress: ProcessingProgress?, queued: Int, awaitingNames: Int, busy: Bool) {
        namingTitle =
            switch awaitingNames {
            case ...0: nil
            case 1: "話者を確認…"
            default: "話者を確認（\(awaitingNames)件）…"
            }
        if let progress, let stage = progress.step {
            lines = Self.lines(stage, progress: progress, queued: queued)
        } else {
            lines = busy ? ["処理中"] : []
        }
    }

    private static func lines(_ stage: JobStage, progress: ProcessingProgress, queued: Int) -> [String] {
        let others = queued > 0 ? "ほか\(queued)件待ち" : nil
        if progress.overdue {
            // 長い文なので、待ちの件数は次の行に分ける。
            return ["\(stage.workName)に時間がかかっています"] + (others.map { [$0] } ?? [])
        }
        // 残りの時間は 1 件分なので、ほかに待ちがあるときは全件分と読まれないよう省く。
        if let others { return ["\(stage.activeText)　\(others)"] }
        // 解析のあとには話者の確認が入ることがあるので、残りの時間は議事録を作っている間だけ出す。
        guard stage == .generatingProtocol, let minutes = progress.remainingMinutes else { return [stage.activeText] }
        return ["\(stage.activeText)・" + (minutes < 1 ? "残り1分未満" : "残り約\(minutes)分")]
    }
}

extension JobStage {
    /// 今していること。
    fileprivate var activeText: String {
        switch self {
        case .transcribing: "文字起こし中"
        // 発言を話者ごとに分ける段階。名前まで決まったようには見せない。
        case .diarizing: "話者ごとに整理中"
        case .generatingProtocol: "議事録を作成中"
        }
    }

    /// 「…に時間がかかっています」の前に置く名前。
    fileprivate var workName: String {
        switch self {
        case .transcribing: "文字起こし"
        case .diarizing: "話者の整理"
        case .generatingProtocol: "議事録の作成"
        }
    }
}

/// 閉じているときのメニューバーの印。上にあるものを優先する。
package enum MenuBarIcon: Sendable, Equatable {
    case recording
    case permissionMissing
    case awaitingNames
    /// 議事録を作っている。円の埋まり具合は概算。
    case writing(percent: Int)
    /// 解析中、または時間の見込みを出せない処理中。
    case processing
    case watching
    case idle

    package init(
        recording: Bool, permissionMissing: Bool, watching: Bool, progress: ProcessingProgress?, awaitingNames: Int,
        busy: Bool
    ) {
        if recording {
            self = .recording
        } else if permissionMissing {
            self = .permissionMissing
        } else if awaitingNames > 0 {
            self = .awaitingNames
        } else if let progress, progress.step == .generatingProtocol, progress.remainingMinutes != nil {
            self = .writing(percent: progress.percent)
        } else if progress?.step != nil || busy {
            self = .processing
        } else {
            self = watching ? .watching : .idle
        }
    }

    /// 印に使う SF Symbols の名前。円は描くので nil。
    package var symbolName: String? {
        switch self {
        case .recording: "record.circle"
        case .permissionMissing: "exclamationmark.triangle"
        case .awaitingNames: "person.fill.checkmark"
        case .writing: nil
        case .processing: "doc.text"
        case .watching: "waveform.badge.magnifyingglass"
        case .idle: "waveform"
        }
    }

    /// 読み上げの文。割合は読まない。印は 1 つでも、重なっている状態と要る操作はすべて伝える。
    package static func accessibilityLabel(
        recording: Bool, permissionProblem: String?, watching: Bool, summary: ProcessingSummary
    ) -> String {
        var parts: [String] = []
        if recording { parts.append("録音中") }
        if let permissionProblem { parts.append(permissionProblem) }
        if summary.namingTitle != nil { parts.append("話者の確認が必要です") }
        parts += summary.lines
        if parts.isEmpty { parts.append(watching ? "会議の開始を待っています" : "待機中") }
        return AppIdentity.displayName + "、" + parts.joined(separator: "、")
    }
}
