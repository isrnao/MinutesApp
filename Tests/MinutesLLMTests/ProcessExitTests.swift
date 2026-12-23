import Foundation
import Testing
import os

@testable import MinutesLLM

/// 議事録サーバーの止め方。子は `/bin/sleep` の実プロセスで確かめる。
@Suite struct ProcessExitTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("process-exit-\(UUID().uuidString)")

    /// `ignoreTerm` なら、終了の合図（SIGTERM）を無視する子にする。
    private func script(ignoreTerm: Bool = false) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(ignoreTerm ? "stubborn" : "server")
        // 合図を無視する子は、設定を済ませてから「ready」と書く（テストはそれを読んでから止める）。
        let body =
            ignoreTerm
            ? "#!/bin/sh\ntrap '' TERM\necho ready\nexec /bin/sleep 30\n" : "#!/bin/sh\nexec /bin/sleep 30\n"
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func launch(_ url: URL, output: Pipe? = nil) throws -> (Process, ProcessExit) {
        let server = Process()
        server.executableURL = url
        if let output { server.standardOutput = output }
        let exit = ProcessExit()
        server.terminationHandler = { _ in exit.markExited() }
        try server.run()
        return (server, exit)
    }

    @Test func waitReturnsOnExitOrTimeout() async {
        let exit = ProcessExit()
        #expect(await exit.wait(timeout: .milliseconds(50)) == false)
        Task {
            try? await Task.sleep(for: .milliseconds(30))
            exit.markExited()
        }
        #expect(await exit.wait(timeout: .seconds(5)))
        // 終わったあとは、すぐに戻る。
        #expect(await exit.wait(timeout: .zero))
    }

    /// 呼んだ Task が取り消されていても、時間より前に諦めない。
    @Test func waitIgnoresCancellation() async {
        let exit = ProcessExit()
        let waiting = Task { await exit.wait(timeout: .seconds(5)) }
        waiting.cancel()
        try? await Task.sleep(for: .milliseconds(50))
        exit.markExited()
        #expect(await waiting.value)
    }

    @Test func stopTerminatesKillsOrSkips() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let (server, exit) = try launch(try script())
        #expect(await ManagedMinutesWriter.stop(server, exit: exit) == .terminated)
        #expect(await ManagedMinutesWriter.stop(server, exit: exit) == .alreadyExited)
        // 合図を無視する子は、待つ時間のあとで強制終了する。
        let ready = Pipe()
        let (stubborn, stubbornExit) = try launch(try script(ignoreTerm: true), output: ready)
        #expect(String(decoding: ready.fileHandleForReading.availableData, as: UTF8.self) == "ready\n")
        let result = await ManagedMinutesWriter.stop(stubborn, exit: stubbornExit, terminateGrace: .milliseconds(200))
        #expect(result == .killed)
        #expect(!stubborn.isRunning)
    }

    /// 起動して止める流れを 4 つ並べて 60 回くり返し、全部が戻ることを確かめる。戻らなければ、待たずに失敗にする。
    /// 前の待ち方（`waitUntilExit()`）の止まり方は、このテストの中では再現しなかった。再現は試験用のプログラムで行った
    /// （1 つずつ 400 回で 7〜12 回目に止まり、並べて 300 回で 4〜7 回戻らなかった）。
    @Test func repeatedStopsAlwaysReturn() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try script()
        let done = OSAllocatedUnfairLock(initialState: 0)
        let total = 60
        // 投げたままにする Task: 戻らなかった場合にテストまで止めないため、終わりを待たない。
        Task.detached {
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<total {
                    if index >= 4 { await group.next() }
                    group.addTask {
                        guard let (server, exit) = try? self.launch(url) else { return }
                        try? await Task.sleep(for: .milliseconds(Int.random(in: 0...20)))
                        if await ManagedMinutesWriter.stop(server, exit: exit) != .gaveUp {
                            done.withLock { $0 += 1 }
                        }
                    }
                }
            }
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while done.withLock({ $0 }) < total, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(done.withLock { $0 } == total)
    }
}
