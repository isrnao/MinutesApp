import Foundation
import Testing

@testable import MinutesCore

@Suite struct MeetingWarningTests {
    @Test func kindsAreSavedByNameAndHaveDistinctMessages() throws {
        let data = try JSONEncoder().encode(MeetingWarning.allCases)
        #expect(try JSONDecoder().decode([String].self, from: data) == MeetingWarning.allCases.map(\.rawValue))
        #expect(try JSONDecoder().decode([MeetingWarning].self, from: data) == MeetingWarning.allCases)
        #expect(Set(MeetingWarning.allCases.map(\.message)).count == MeetingWarning.allCases.count)
        #expect(MeetingWarning.allCases.allSatisfy { $0.message.hasSuffix("。") })
    }

    /// 前の版は文のまま保存した。処理待ちの会議を、更新したあとも読めるようにする。
    @Test func formerSentencesStillDecode() throws {
        let saved = [
            "Microphone could not be opened — recording the meeting app only",
            "Recovered after an unexpected stop",
            "Speaker diarization failed",
            "マイクの音声が無いか短すぎるため、相手側だけを文字起こししました。",
            "エコー除去の効果がほとんど無かったため、マイクは元の音声を使いました。",
            "議事録を作成できませんでした。文字起こしは保存済みです。",
            "知らない文",
        ]
        let warnings = try JSONDecoder().decode([MeetingWarning].self, from: JSONEncoder().encode(saved))
        #expect(
            warnings == [
                .microphoneUnavailable, .recoveredRecording, .diarizationFailed, .microphoneUnusable,
                .echoRemovalTooWeak, .minutesFailed, .unknown,
            ])
    }
}
