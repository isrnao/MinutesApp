import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

@Suite struct ProcessingTimeSamplesTests {
    private func entry(_ job: String, _ stage: String, _ seconds: Double, audio: Double) -> ProcessingTimeLog.Entry {
        ProcessingTimeLog.Entry(
            ts: "2026-12-18T00:00:00Z", jobID: job, stage: stage, wallClockSeconds: seconds, audioSeconds: audio,
            engine: "test", diarizerMode: "nemotron", peakFootprintBytes: nil)
    }

    @Test func echoJoinsTranscriptionAndMinutesBorrowTheAudioLength() {
        let samples = ProcessingTimeLog.samples([
            entry("a", "echoCancelling", 5, audio: 300),
            entry("a", "transcribing", 20, audio: 300),
            entry("a", "diarizing", 8, audio: 300),
            entry("a", "generatingMinutes", 60, audio: 0),
            // 前の版の段階の名前。
            entry("a", "generatingProtocol", 70, audio: 0),
            // 文字起こしの記録が無いジョブの議事録は、音声の長さが分からないので使わない。
            entry("b", "generatingMinutes", 40, audio: 0),
        ])
        #expect(
            samples == [
                .init(stage: .transcribing, audioSeconds: 300, seconds: 25),
                .init(stage: .diarizing, audioSeconds: 300, seconds: 8),
                .init(stage: .generatingMinutes, audioSeconds: 300, seconds: 60),
                .init(stage: .generatingMinutes, audioSeconds: 300, seconds: 70),
            ])
    }

    @Test func readsTailAcrossBlockBoundaryWithoutFinalNewline() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let encoder = JSONEncoder()
        var data = Data()
        for index in 0..<450 {
            data.append(try encoder.encode(entry(String(index), "transcribing", 1, audio: 2)))
            if index < 449 { data.append(10) }
        }
        try data.write(to: url)
        #expect(data.count > 65_536)
        #expect(ProcessingTimeLog.read(url).map(\.jobID) == (50..<450).map(String.init))
        #expect(ProcessingTimeLog.read(url, limit: 1).first?.jobID == "449")
        #expect(ProcessingTimeLog.read(url, limit: 0).isEmpty)
    }

    @Test func readingSkipsBrokenLines() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timing-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let log = ProcessingTimeLog(url: url)
        await log.append(entry("a", "transcribing", 20, audio: 300))
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{壊れた行\n".utf8))
        try handle.close()
        await log.append(entry("a", "diarizing", 8, audio: 300))
        #expect(ProcessingTimeLog.read(url).map(\.stage) == ["transcribing", "diarizing"])
        #expect(ProcessingTimeLog.read(url.appendingPathExtension("missing")).isEmpty)
    }
}
