import Foundation
import Testing

@testable import MinutesCore

@Suite struct PromptBuilderTests {
    private let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-10 14:05:30 UTC
    private let start = Date(timeIntervalSince1970: 1_796_911_530)

    @Test func systemPromptStartsWithMeetingTime() {
        let prompt = PromptBuilder.build(
            template: "Lang={LANGUAGE} Date={MEETING_DATE} Time={MEETING_TIME}",
            language: "Japanese",
            meetingStart: start,
            transcript: "[00:00] SPEAKER_0: こんにちは",
            timeZone: utc
        )
        let expected =
            "Date: 2026-12-10\nTime: 14:05\n\n"
            + "Lang=Japanese Date=2026-12-10 Time=14:05"
        #expect(prompt.system == expected)
        #expect(prompt.user == "[00:00] SPEAKER_0: こんにちは")
    }

    @Test func importWithoutDateUsesUnknownAndNoPreamble() {
        let prompt = PromptBuilder.build(
            template: "{MEETING_DATE} {MEETING_TIME} {LANGUAGE}", language: "Japanese", meetingStart: nil,
            transcript: "[00:00] SPEAKER_0: x")
        #expect(prompt.system == "Unknown Unknown Japanese")
    }
}

@Suite struct OutputNamingTests {
    @Test(arguments: [
        ("01_poc_kickoff", "01_poc_kickoff"),
        ("Weekly Sync", "weekly_sync"),
        ("定例 会議（第3回）", "定例_会議第3回"),
        ("20261208_0930_定例", "定例"),
        ("20261208_093000_20261208_0930_定例", "定例"),
        ("20261208_0930_", "20261208_0930_"),
        ("!!!", "meeting"),
        ("", "meeting"),
    ])
    func slug(_ title: String, _ expected: String) {
        #expect(OutputNaming.slug(title) == expected)
    }

    @Test func basenameJoinsDateSlugAndShortID() throws {
        let id = try #require(UUID(uuidString: "A83B3AFE-1234-4321-ABCD-0123456789AB"))
        let start = Date(timeIntervalSince1970: 1_796_895_000)  // 2026-12-10 09:30 UTC
        let name = OutputNaming.basename(
            title: "定例", start: start, id: id, timeZone: try #require(TimeZone(identifier: "UTC")))
        #expect(name == "20261210_0930_定例_a83b3afe")
    }
}

@Suite struct UsableTracksTests {
    @Test(arguments: [
        (1600, 1600, UsableTracks.both),
        (1600, 1599, UsableTracks.appOnly),
        (0, 1600, UsableTracks.micOnly),
        (10, 10, UsableTracks.neither),
    ])
    func resolve(_ app: Int, _ mic: Int, _ expected: UsableTracks) {
        #expect(UsableTracks(appFrames: app, micFrames: mic) == expected)
    }

    @Test func notesOnlyWhenOneTrackIsMissing() {
        #expect(UsableTracks.both.transcriptNote == nil)
        #expect(UsableTracks.appOnly.transcriptNote?.contains("相手側の音声だけ") == true)
        #expect(UsableTracks.micOnly.warning?.hasPrefix("相手側") == true)
    }
}

@Suite struct JobStateTests {
    private let date = Date(timeIntervalSinceReferenceDate: 0)

    @Test func happyPathWithNaming() throws {
        var state = JobState.waiting
        state = try state.applying(.start)
        state = try state.applying(.transcribed)
        state = try state.applying(.diarized(needsNaming: true, at: date))
        #expect(state == .awaitingNames(since: date))
        state = try state.applying(.namesResolved)
        state = try state.applying(.minutesWritten)
        #expect(state == .done)
    }

    @Test func failuresAfterTranscriptionContinue() throws {
        #expect(try JobState.diarizing.applying(.stageFailed(.diarizing, reason: "x")) == .writingMinutes)
        #expect(try JobState.writingMinutes.applying(.stageFailed(.generatingProtocol, reason: "x")) == .done)
        #expect(
            try JobState.transcribing.applying(.stageFailed(.transcribing, reason: "x"))
                == .failed(stage: .transcribing, reason: "x"))
    }

    @Test func rejectsImpossibleTransitions() {
        #expect(throws: JobTransitionError.self) { try JobState.waiting.applying(.minutesWritten) }
        #expect(throws: JobTransitionError.self) { try JobState.done.applying(.start) }
        #expect(throws: JobTransitionError.self) {
            try JobState.diarizing.applying(.stageFailed(.transcribing, reason: "x"))
        }
    }

    @Test func resumeRestartsTranscriptionFromWaiting() {
        #expect(JobState.transcribing.resumePoint == .waiting)
        #expect(JobState.awaitingNames(since: date).resumePoint == .awaitingNames(since: date))
    }
}
