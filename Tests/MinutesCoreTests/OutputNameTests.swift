import Foundation
import Testing

@testable import MinutesCore

@Suite struct OutputNameTests {
    private let tokyo = TimeZone(secondsFromGMT: 9 * 3600)!

    @Test func readsBackWhatNamingWrote() throws {
        let id = UUID()
        let start = Date(timeIntervalSince1970: 1_798_419_600)
        for title in ["定例", "a_b__c", "2026_計画-第2回", "_", "x"] {
            let text = OutputNaming.basename(title: title, start: start, id: id, timeZone: tokyo)
            let name = try #require(OutputName(text, timeZone: tokyo))
            #expect(name.text == text)
            #expect(name.title == OutputNaming.slug(title))
            #expect(name.shortID == OutputNaming.shortID(id))
            #expect(name.start == start)
        }
    }

    @Test(arguments: [
        "", "20261228_1000_0a1b2c3d", "20261228_1000__0a1b2c3d", "20261228_1000_定例_0A1B2C3D",
        "20261228_1000_定例_0a1b2c3", "20261228_1000_定例_0a1b2c3d ", "20261228_1000_定例_0a1b2c3d (1)",
        "20261228_1000_定例_0a1b2c3g", "20261328_1000_定例_0a1b2c3d", "20260230_1000_定例_0a1b2c3d",
        "20261228_2400_定例_0a1b2c3d", "20261228_1060_定例_0a1b2c3d", "20261228-1000_定例_0a1b2c3d",
        "20261228_100000_定例_0a1b2c3d", "２０２６1228_1000_定例_0a1b2c3d", "定例",
    ])
    func rejectsOtherForms(_ text: String) {
        #expect(OutputName(text, timeZone: tokyo) == nil)
    }
}

@Suite struct TranscriptTimestampTests {
    private func seconds(_ text: String) -> [Int] { TranscriptTimestamp.all(in: text).map(\.seconds) }

    @Test func readsWhatTheFormatterWrote() {
        let lines = [0.0, 59.9, 750, 3599, 3600, 45_296].map {
            TranscriptSegment(start: $0, end: $0 + 1, text: "はい", speaker: "A").formattedLine
        }
        #expect(seconds(lines.joined(separator: "\n")) == [0, 59, 750, 3599, 3600, 45_296])
    }

    @Test func rangesCountUTF16AndCoverOnlyTheBrackets() throws {
        let text = "[00:05] 𠮷野: 👨‍👩‍👧です\n[1:02:03] B: 次"
        let found = TranscriptTimestamp.all(in: text)
        #expect(found.map { (text as NSString).substring(with: $0.range) } == ["[00:05]", "[1:02:03]"])
        #expect(found.map(\.seconds) == [5, 3723])
    }

    @Test(arguments: [
        "[12:60] A: x", "[60:00] A: x", "[1:60:00] A: x", "[0:01:02] A: x", "[01:02:03] A: x", "[100:00:00] A: x",
        "[5:07] A: x", "[12:3] A: x", "[12:30]A: x", " [12:30] A: x", "A: [12:30] x", "(12:30) A: x", "[12:30",
        "[12:30]", "[-1:30] A", "[1２:30] A", "[12:30:] A", "[::] A", "[] A", "[99999999999999999999:00] A",
        "https://example.invalid/[12:30] ",
    ])
    func ignoresAnythingElse(_ line: String) {
        #expect(seconds(line).isEmpty)
    }

    @Test func emptyAndTrailingNewlines() {
        #expect(seconds("").isEmpty)
        #expect(seconds("\n\n[00:01] A: x\n\n") == [1])
    }
}

@Suite struct PlaybackTimelineTests {
    private let rate = 16_000

    @Test func positiveDelayMovesOnlyTheMicrophone() {
        let line = PlaybackTimeline(micDelay: 2, appFrames: nil, micFrames: nil)
        #expect(line.fileTime(atMeetingTime: 750, in: .app) == 750)
        #expect(line.fileTime(atMeetingTime: 750, in: .mic) == 748)
        #expect(line.fileTime(atMeetingTime: 750, in: .mix) == 750)
        #expect(line.fileTime(atMeetingTime: 1, in: .mic) == -1)
        #expect(line.meetingTime(atFileTime: 748, in: .mic) == 750)
    }

    @Test func zeroDelayIsNotCorrectedTwice() {
        let line = PlaybackTimeline(micDelay: 0, appFrames: nil, micFrames: nil)
        for track in RecordingTrack.allCases { #expect(line.fileTime(atMeetingTime: 12, in: track) == 12) }
    }

    @Test func negativeDelayFollowsTheMixLayout() throws {
        let line = PlaybackTimeline(micDelay: -1.5, appFrames: 60 * rate, micFrames: 60 * rate)
        #expect(line.fileTime(atMeetingTime: 10, in: .app) == 10)
        #expect(line.fileTime(atMeetingTime: 10, in: .mic) == 11.5)
        #expect(line.fileTime(atMeetingTime: 10, in: .mix) == 11.5)
        // アプリ音声がずれより短いと、ミックスは無音を足さずに作られる。
        let short = PlaybackTimeline(micDelay: -1.5, appFrames: rate, micFrames: 60 * rate)
        #expect(short.fileTime(atMeetingTime: 0.5, in: .mix) == 0.5)
    }

    @Test func extremeDelayIsClampedLikeTheRecorder() {
        let line = PlaybackTimeline(micDelay: 500, appFrames: nil, micFrames: nil)
        #expect(line.fileTime(atMeetingTime: 100, in: .mic) == 100 - MicDelay.maxMagnitude)
    }

    @Test func unknownInformationIsNotGuessed() {
        let missing = PlaybackTimeline(micDelay: nil, appFrames: nil, micFrames: nil)
        #expect(missing.fileTime(atMeetingTime: 5, in: .app) == 5)
        #expect(missing.fileTime(atMeetingTime: 5, in: .mic) == nil)
        #expect(missing.fileTime(atMeetingTime: 5, in: .mix) == nil)
        #expect(
            PlaybackTimeline(micDelay: .nan, appFrames: nil, micFrames: nil).fileTime(atMeetingTime: 5, in: .mic) == nil
        )
        // 負のずれでは、アプリ音声の長さが分からないとミックスの先頭が決まらない。
        let noApp = PlaybackTimeline(micDelay: -1, appFrames: nil, micFrames: rate)
        #expect(noApp.fileTime(atMeetingTime: 5, in: .mix) == nil)
        #expect(noApp.fileTime(atMeetingTime: 5, in: .mic) == 6)
    }
}
