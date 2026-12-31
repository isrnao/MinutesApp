import Foundation
import Testing

@testable import MinutesCore
@testable import MinutesPipeline

@Suite struct MeetingResultsTests {
    private let transcript = "/tmp/架空/議事録/会議.txt"
    private let minutes = "/tmp/架空/議事録/会議.md"
    private let recordings = RecordingFiles(directory: URL(fileURLWithPath: "/tmp/架空/staging"), name: "会議")

    private func report(
        _ state: JobReport.Status = .done, transcript: String? = nil, minutes: String? = nil,
        warnings: [MeetingWarning] = []
    ) -> JobReport {
        JobReport(
            jobID: UUID(), name: "会議", state: state, error: nil, warnings: warnings, transcriptPath: transcript,
            protocolPath: minutes, echo: .notMeasured, viability: nil, stages: [:], peakFootprintBytes: nil)
    }

    private func finished(_ report: JobReport, exists: @escaping (URL) -> Bool = { _ in true }) -> FinishedMeeting {
        FinishedMeeting(report: report, recordings: recordings, exists: exists)
    }

    @Test func successOffersTheMinutes() {
        let meeting = finished(report(transcript: transcript, minutes: minutes))
        #expect(meeting.outcome == .minutes(URL(fileURLWithPath: minutes)))
        #expect(meeting.actionTitle == "議事録を開く")
        #expect(meeting.message == nil)
        #expect(!meeting.needsAttention)
    }

    @Test func warningsStayUntilOpened() {
        let meeting = finished(
            report(transcript: transcript, minutes: minutes, warnings: [.diarizationFailed, .recordingNotMoved]))
        #expect(meeting.message == "議事録を保存しました（警告2件）")
        #expect(meeting.needsAttention)
    }

    @Test func rebuildFailuresStayVisibleAfterTheMeeting() {
        let meeting = finished(
            report(
                transcript: transcript, minutes: minutes,
                warnings: [.otherSideRebuildFailed, .microphoneRebuildFailed]))
        #expect(meeting.message == "議事録を保存しました（相手側の録音を途中で再開できませんでした。マイクの録音を途中で再開できませんでした。）")
        #expect(meeting.needsAttention)
    }

    /// 文字起こしできなかった側は、件数だけにせず、どちらかを出す。
    @Test func missingTranscriptionNamesTheSide() {
        let whole = finished(
            report(
                transcript: transcript, minutes: minutes,
                warnings: [TranscriptionLoss.whole(.remote).warning, .diarizationFailed]))
        #expect(whole.message == "議事録を保存しました（相手側の音声を文字起こしできませんでした。警告2件）")
        #expect(whole.needsAttention)
        let part = finished(
            report(
                transcript: transcript, minutes: minutes, warnings: [TranscriptionLoss.part(.local, [0..<30]).warning]))
        #expect(part.message == "議事録を保存しました（マイクの音声の一部を文字起こしできませんでした。）")
        // 残った側に発言が無くても、発言が無かっただけの会議とは言わない。
        let empty = finished(report(transcript: transcript, warnings: [TranscriptionLoss.whole(.remote).warning]))
        #expect(empty.message == "議事録に使える発言がありませんでした（相手側の音声を文字起こしできませんでした。）")
    }

    @Test func onlyCompletedMinutesAreAnnounced() {
        let done = finished(report(transcript: transcript, minutes: minutes))
        #expect(done.completionNotice == "")
        let warned = finished(
            report(transcript: transcript, minutes: minutes, warnings: [.diarizationFailed, .recordingNotMoved]))
        #expect(warned.completionNotice == "警告が2件あります")
        #expect(finished(report(transcript: transcript)).completionNotice == nil)
        #expect(finished(report(.error)).completionNotice == nil)
    }

    @Test func failedMinutesOfferTheTranscript() {
        let failed = finished(report(transcript: transcript, warnings: [.minutesFailed]))
        #expect(failed.outcome == .transcriptOnly(URL(fileURLWithPath: transcript), reason: .generationFailed))
        #expect(failed.message == "議事録の作成に失敗しました")
        #expect(failed.actionTitle == "文字起こしを開く")
        // 失敗そのものを、警告として二重に数えない。
        #expect(failed.warningCount == 0)
        // 使える発言が無くて作らなかったときは、失敗と言わない。
        let skipped = finished(report(transcript: transcript))
        #expect(skipped.outcome == .transcriptOnly(URL(fileURLWithPath: transcript), reason: .noUsableSpeech))
        #expect(skipped.message == "議事録に使える発言がありませんでした")
    }

    @Test func recordingIsCalledSavedOnlyWhenItExists() {
        let kept = finished(report(.error))
        #expect(kept.outcome == .failed(recording: recordings.app))
        #expect(kept.message == "会議の処理に失敗しました。録音は保存済みです")
        let onlyMicrophone = finished(report(.error)) { $0 == self.recordings.mic }
        #expect(onlyMicrophone.outcome == .failed(recording: recordings.mic))
        let lost = finished(report(.error)) { _ in false }
        #expect(lost.outcome == .failed(recording: nil))
        #expect(lost.message == "会議の処理に失敗しました")
    }

    @Test func missingTranscriptIsNotOffered() {
        let gone = finished(report(transcript: transcript, warnings: [.minutesFailed])) { _ in false }
        #expect(gone.outcome == .failed(recording: nil))
    }

    @Test func successDoesNotHideAnEarlierFailure() {
        var results = MeetingResults()
        let failure = finished(report(.error))
        let success = finished(report(transcript: transcript, minutes: minutes))
        results.add(failure)
        results.add(success)
        #expect(results.attention == [failure])
        #expect(results.latest == success)
        // 次の処理が始まると、成功だけが消える。
        results.processingStarted()
        #expect(results.attention == [failure])
        #expect(results.latest == nil)
        results.resolve(failure.id)
        #expect(results == MeetingResults())
    }

    @Test func resolvingOneFailureKeepsTheOthers() {
        var results = MeetingResults()
        let first = finished(report(.error))
        let second = finished(report(transcript: transcript, warnings: [.minutesFailed]))
        results.add(first)
        results.add(second)
        results.resolve(first.id)
        #expect(results.attention == [second])
    }

    @Test func trashedDocumentsLeaveTheMenu() {
        let latest = finished(report(transcript: transcript, minutes: minutes))
        let warned = finished(report(transcript: transcript, minutes: minutes, warnings: [.diarizationFailed]))
        let failed = finished(report(transcript: transcript, warnings: [.minutesFailed]))
        var results = MeetingResults()
        for meeting in [latest, warned, failed] { results.add(meeting) }
        results.documentRemoved(URL(fileURLWithPath: "/tmp/架空/議事録/別の会議.md"))
        #expect(results.latest == latest)
        #expect(results.attention.count == 2)
        results.documentRemoved(URL(fileURLWithPath: minutes))
        #expect(results.latest == nil)
        #expect(results.attention == [failed])
        // 議事録の無い会議では、文字起こしを移したときに消える。
        results.documentRemoved(URL(fileURLWithPath: transcript))
        #expect(results.attention.isEmpty)
    }
}
