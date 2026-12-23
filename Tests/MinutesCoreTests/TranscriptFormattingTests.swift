import Testing

@testable import MinutesCore

@Suite struct TranscriptFormattingTests {
    @Test(arguments: [
        (0.0, "[00:00]"),
        (59.9, "[00:59]"),
        (754.2, "[12:34]"),
        (3599.99, "[59:59]"),
        (3600.0, "[1:00:00]"),
        (7384.5, "[2:03:04]"),
    ])
    func timestamp(_ start: Double, _ expected: String) {
        #expect(TranscriptSegment(start: start, end: start + 1, text: "x").formattedTimestamp == expected)
    }

    @Test func lineWithAndWithoutSpeaker() {
        #expect(
            TranscriptSegment(start: 5, end: 6, text: "はい", speaker: "SPEAKER_0").formattedLine
                == "[00:05] SPEAKER_0: はい")
        #expect(TranscriptSegment(start: 5, end: 6, text: "はい").formattedLine == "[00:05] はい")
    }

    @Test func notePrependedWithBlankLine() {
        let lines = [TranscriptSegment(start: 0, end: 1, text: "a", speaker: "S")]
        #expect(lines.transcriptText(note: nil) == "[00:00] S: a")
        #expect(lines.transcriptText(note: "") == "[00:00] S: a")
        #expect(lines.transcriptText(note: "[N]") == "[N]\n\n[00:00] S: a")
        #expect([TranscriptSegment]().transcriptText(note: "[N]") == "[N]")
    }
}
