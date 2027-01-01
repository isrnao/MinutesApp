import Foundation
import MinutesPipeline
import Testing

@testable import Gijineko

@Suite struct SingleLaunchTests {
    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(UUID().uuidString)")
    }

    private func lease(_ outcome: SingleLaunch.Outcome) -> FileLease? {
        if case .first(let lease) = outcome { return lease }
        return nil
    }

    @Test func secondLaunchIsRefusedUntilTheFirstEnds() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var first = lease(SingleLaunch.claim(folder, patience: .zero))
        #expect(first != nil)
        guard case .alreadyRunning = SingleLaunch.claim(folder, patience: .zero) else {
            Issue.record("2 つ目が起動した")
            return
        }
        // 別のデータのフォルダなら、並べて使える。
        let other = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: other) }
        #expect(lease(SingleLaunch.claim(other, patience: .zero)) != nil)
        first = nil
        #expect(lease(SingleLaunch.claim(folder, patience: .zero)) != nil)
    }

    /// 入れ替えの直後は、前のアプリが終わるのを待って起動する。
    @Test func waitsForThePreviousAppToEnd() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var previous = lease(SingleLaunch.claim(folder, patience: .zero))
        #expect(previous != nil)
        let waiting = Task.detached { self.lease(SingleLaunch.claim(folder, patience: .seconds(60))) != nil }
        try await Task.sleep(for: .milliseconds(300))
        previous = nil
        #expect(await waiting.value)
    }

    @Test func unusableFolderDoesNotBlockTheLaunch() throws {
        let file = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("x".utf8).write(to: file)
        guard case .unknown = SingleLaunch.claim(file, patience: .zero) else {
            Issue.record("ロックを取れたことになった")
            return
        }
    }
}
