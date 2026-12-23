import Testing

@testable import MinutesPipeline

@Suite struct ProcessMemoryTests {
    @Test func snapshotReportsPeakAtLeastCurrent() throws {
        let snapshot = try #require(ProcessMemory.snapshot())
        #expect(snapshot.current > 0)
        #expect(snapshot.peak >= snapshot.current)
    }
}
