import Darwin
import Foundation
import Testing

@testable import MinutesLLM

/// アプリが先に終わったときの見張り役。アプリが消えることは、書き口を閉じて確かめる
/// （プロセスが終わると、カーネルが同じように閉じる）。
@Suite struct ServerWatchdogTests {
    private func launch(_ path: String, _ arguments: [String], output: Pipe? = nil) throws -> (Process, ProcessExit) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if let output { process.standardOutput = output }
        let exit = ProcessExit()
        process.terminationHandler = { _ in exit.markExited() }
        try process.run()
        return (process, exit)
    }

    /// 見張り役の終わりは番号で待つ（知らせの受け口は、見張り役の側に置いていない）。
    private func exits(_ process: Process) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        return !process.isRunning
    }

    @Test func stopsServerWhenAppDisappears() async throws {
        let (server, exit) = try launch("/bin/sleep", ["30"])
        defer { if server.isRunning { _ = Darwin.kill(server.processIdentifier, SIGKILL) } }
        let watchdog = try ServerWatchdog(server: server.processIdentifier)
        // あとから起動した子が残っていても、書き口は渡っていないので終わりが届く。
        let (other, _) = try launch("/bin/sleep", ["30"])
        defer { other.terminate() }
        #expect(await exit.wait(timeout: .milliseconds(300)) == false)
        try watchdog.lifeline.close()
        #expect(await exit.wait(timeout: .seconds(5)))
        #expect(server.terminationStatus == SIGTERM)
        #expect(try await exits(watchdog.process))
        #expect(other.isRunning)
    }

    @Test func killsServerThatIgnoresTermination() async throws {
        let ready = Pipe()
        let (server, exit) = try launch(
            "/bin/sh", ["-c", "trap '' TERM; echo ready; exec /bin/sleep 30"], output: ready)
        defer { if server.isRunning { _ = Darwin.kill(server.processIdentifier, SIGKILL) } }
        #expect(String(decoding: ready.fileHandleForReading.availableData, as: UTF8.self) == "ready\n")
        let watchdog = try ServerWatchdog(server: server.processIdentifier, terminateGrace: .milliseconds(200))
        try watchdog.lifeline.close()
        #expect(await exit.wait(timeout: .seconds(5)))
        #expect(server.terminationStatus == SIGKILL)
        #expect(try await exits(watchdog.process))
    }

    /// 役目を終えた見張り役は、サーバーの番号に触れずに消える。
    @Test func dismissedWatchdogLeavesProcessAlone() async throws {
        let (server, exit) = try launch("/bin/sleep", ["30"])
        defer { server.terminate() }
        let watchdog = try ServerWatchdog(server: server.processIdentifier)
        watchdog.dismiss()
        #expect(try await exits(watchdog.process))
        #expect(await exit.wait(timeout: .milliseconds(300)) == false)
        #expect(server.isRunning)
    }
}
