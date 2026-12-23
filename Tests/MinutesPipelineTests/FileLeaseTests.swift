import Foundation
import Testing

@testable import MinutesPipeline

@Suite struct FileLeaseTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test func twoIndependentGatesRespectTheSameLock() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("models.lock")
        let first = HeavyWorkGate(lockURL: url)
        let second = HeavyWorkGate(lockURL: url)
        try await first.withPermit(.transcriptionModel) {
            #expect(try FileLease(at: url, create: false) == nil)
            let pending = Task {
                try await second.withPermit(.minutesGeneration) { Issue.record("重い処理が重なりました") }
            }
            try await Task.sleep(for: .milliseconds(50))
            pending.cancel()
            await #expect(throws: CancellationError.self) { try await pending.value }
        }
        #expect(try await second.withPermit(.diarizationModel) { 42 } == 42)
        #expect(try FileLease(at: url, create: false) != nil)
    }

    @Test func existingReadOnlyModelLockStillExcludesOtherGates() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("models.lock")
        try Data().write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
        let lease = try #require(try FileLease.acquireModelLock(at: url))
        try withExtendedLifetime(lease) { () throws in
            #expect(try FileLease.acquireModelLock(at: url) == nil)
        }
    }

    @Test func refusesToFollowLinkAndReleasesQueueAfterFailure() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("models.lock")
        let target = directory.appendingPathComponent("target")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let gate = HeavyWorkGate(lockURL: url)
        await #expect(throws: POSIXError.self) {
            try await gate.withPermit(.minutesGeneration) { Issue.record("ロックに失敗した処理が実行されました") }
        }
        try FileManager.default.removeItem(at: url)
        #expect(try await gate.withPermit(.transcriptionModel) { 7 } == 7)
    }
}
