import Foundation
import MinutesCore

/// 終わった会議の結果のうち、メニューに出すもの。会議名は持たない。
package struct FinishedMeeting: Sendable, Equatable, Identifiable {
    package enum Outcome: Sendable, Equatable {
        case minutes(URL)
        case transcriptOnly(URL, reason: MissingMinutes)
        /// `recording` は、残っていることを確かめた録音。確かめられなければ nil。
        case failed(recording: URL?)
    }

    package enum MissingMinutes: Sendable, Equatable {
        case generationFailed
        /// 使える発言が残らず、議事録を作らなかった。
        case noUsableSpeech
    }

    package var id: UUID
    package var outcome: Outcome
    /// 結果の文で伝えていない警告の数。
    package var warningCount: Int
    /// 件数だけでは足りない、録音と文字起こしの欠損。
    package var lossMessages: [String]

    /// - Parameters:
    ///   - recordings: 録音中の作業フォルダのファイル。失敗したジョブでは、ここに残っている。
    ///   - exists: 残っていない文字起こしや録音を、残っていると伝えないために確かめる。
    package init(
        report: JobReport, recordings: RecordingFiles?,
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) {
        let transcript = report.transcriptPath.map { URL(fileURLWithPath: $0) }
        let generationFailed = report.warnings.contains(JobRunner.minutesFailedWarning)
        id = report.jobID
        if report.state == "done", let minutes = report.protocolPath {
            outcome = .minutes(URL(fileURLWithPath: minutes))
        } else if report.state == "done", let transcript, exists(transcript) {
            outcome = .transcriptOnly(transcript, reason: generationFailed ? .generationFailed : .noUsableSpeech)
        } else {
            outcome = .failed(recording: recordings?.all.first(where: exists))
        }
        warningCount = report.warnings.count(where: { $0 != JobRunner.minutesFailedWarning })
        lossMessages =
            RecordingWarning.menuMessages(in: report.warnings) + TranscriptionLoss.menuMessages(in: report.warnings)
    }

    /// 利用者が見るまで残すもの。警告の無い成功は、次の処理が始まれば消してよい。
    package var needsAttention: Bool {
        if case .minutes = outcome { return warningCount > 0 }
        return true
    }

    /// 選べない説明の行。警告の無い成功は、開くボタンだけで伝わるので nil。
    package var message: String? {
        switch outcome {
        case .minutes:
            if !lossMessages.isEmpty {
                let detail = lossMessages.joined(separator: "。")
                return warningCount > lossMessages.count
                    ? "議事録を保存しました（\(detail)。警告\(warningCount)件）"
                    : "議事録を保存しました（\(detail)）"
            }
            return warningCount > 0 ? "議事録を保存しました（警告\(warningCount)件）" : nil
        case .transcriptOnly(_, .generationFailed): return "議事録の作成に失敗しました"
        case .transcriptOnly(_, .noUsableSpeech):
            // 片側を文字起こしできなかった会議を、発言が無かっただけの会議と見分ける。
            let losses = lossMessages.joined(separator: "。")
            return losses.isEmpty ? "議事録に使える発言がありませんでした" : "議事録に使える発言がありませんでした（\(losses)）"
        case .failed(let recording):
            return recording == nil ? "会議の処理に失敗しました" : "会議の処理に失敗しました。録音は保存済みです"
        }
    }

    /// 議事録の完成を知らせる通知の本文。警告が無ければ空（見出しだけで伝わる）。議事録ができていなければ nil（失敗はメニューに残る）。
    package var completionNotice: String? {
        guard case .minutes = outcome else { return nil }
        return warningCount > 0 ? "警告が\(warningCount)件あります" : ""
    }

    /// 開くと、このファイルを出すか。
    package func isDocument(at url: URL) -> Bool {
        switch outcome {
        case .minutes(let own), .transcriptOnly(let own, _):
            own.standardizedFileURL.path == url.standardizedFileURL.path
        case .failed: false
        }
    }

    package var actionTitle: String {
        switch outcome {
        case .minutes: "議事録を開く"
        case .transcriptOnly: "文字起こしを開く"
        case .failed: "保存先を確認…"
        }
    }
}

/// メニューに残す結果。失敗と警告は、あとから来た成功では消さない。
package struct MeetingResults: Sendable, Equatable {
    /// 利用者がまだ開いていない失敗と警告（古い順）。
    package private(set) var attention: [FinishedMeeting] = []
    /// 直前の、問題の無い成功。
    package private(set) var latest: FinishedMeeting?

    package init() {}

    package mutating func add(_ meeting: FinishedMeeting) {
        attention.removeAll { $0.id == meeting.id }
        if meeting.needsAttention {
            attention.append(meeting)
        } else {
            latest = meeting
        }
    }

    /// 過去の成功を、新しい会議の進み具合と並べない。
    package mutating func processingStarted() { latest = nil }

    /// 開いて確かめたものを消す。
    package mutating func resolve(_ id: FinishedMeeting.ID) {
        attention.removeAll { $0.id == id }
        if latest?.id == id { latest = nil }
    }

    /// 履歴の画面で議事録か文字起こしをゴミ箱へ移した。開けないボタンを残さない。
    package mutating func documentRemoved(_ url: URL) {
        attention.removeAll { $0.isDocument(at: url) }
        if latest?.isDocument(at: url) == true { latest = nil }
    }
}
