import Foundation
import Testing
import os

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

    /// 子プロセスを起動している最中でも、放したロックはすぐに取り直せる。閉じるだけのときは、約 1 割で取れなかった。
    @Test func releasedLockIsFreeWhileProcessesStart() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let spawning = OSAllocatedUnfairLock(initialState: true)
        let spawner = Thread {
            while spawning.withLock({ $0 }) {
                var pid: pid_t = 0
                var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("true"), nil]
                defer { free(arguments[0]) }
                if posix_spawn(&pid, "/usr/bin/true", nil, nil, &arguments, nil) == 0 { waitpid(pid, nil, 0) }
            }
        }
        spawner.start()
        defer { spawning.withLock { $0 = false } }
        var busy = 0
        for _ in 0..<200 {
            let lease = try FileLease(at: directory, create: false, readOnly: true)
            if lease == nil { busy += 1 }
            withExtendedLifetime(lease) { _ = usleep(200) }
        }
        #expect(busy == 0)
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
