import Foundation
import Testing

@testable import MinutesRuntime

@Suite("アプリの開き直し")
struct AppRelauncherTests {
    private func sleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        return process
    }

    @Test("前のアプリが終わってから開く")
    func opensAfterExit() async throws {
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("開き直し \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: target) }
        let old = try sleeper()
        defer { old.terminate() }
        // open の代わりに touch を使い、開いたことをファイルで確かめる。
        let helper = try AppRelauncher.schedule(app: target, after: old.processIdentifier, opener: "/usr/bin/touch")
        try await Task.sleep(for: .milliseconds(400))
        #expect(!FileManager.default.fileExists(atPath: target.path))
        old.terminate()
        old.waitUntilExit()
        helper.waitUntilExit()
        #expect(helper.terminationStatus == 0)
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test("前のアプリが終わらなければ開かない")
    func givesUp() throws {
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let old = try sleeper()
        defer { old.terminate() }
        let helper = try AppRelauncher.schedule(
            app: target, after: old.processIdentifier, opener: "/usr/bin/touch", attempts: 2)
        helper.waitUntilExit()
        #expect(helper.terminationStatus == 1)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }
}
