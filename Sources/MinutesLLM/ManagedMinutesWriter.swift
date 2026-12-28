import Darwin
import Foundation
import MinutesCore
import os

/// 自分が起動した同梱サーバーにだけ送る。生成が終わるまでを HeavyWorkGate の管理下に置く。
package struct ManagedMinutesWriter: PreparingMinutesWriter {
    private let executable: URL
    private let model: URL
    private let makeSession: @Sendable (String, String) -> URLSession

    package init(executable: URL, model: URL) {
        self.init(executable: executable, model: model, makeSession: { _, _ in OpenAIStreamWriter.makeSession() })
    }

    init(executable: URL, model: URL, makeSession: @escaping @Sendable (String, String) -> URLSession) {
        self.makeSession = makeSession
        self.executable = executable
        self.model = model
    }

    public func write(_ prompt: Prompt) async throws(WriterError) -> String {
        try await writeMeasured(prompt).text
    }

    public func writeMeasured(_ prompt: Prompt) async throws(WriterError) -> WrittenMinutes {
        try await run(review: nil) { _ in prompt }
    }

    /// 判定と議事録を、1 回起動したサーバーで続けて行う。
    public func writeMeasured(review: Prompt, then: @Sendable (String?) -> Prompt) async throws(WriterError)
        -> WrittenMinutes
    {
        try await run(review: review, then: then)
    }

    package func writeMeasured(preparing: @escaping @Sendable () -> Prompt?, then: @Sendable (String?) -> Prompt)
        async throws(WriterError) -> WrittenMinutes
    {
        try await run(review: nil, preparing: preparing, then: then)
    }

    package func suggestNote(_ prompt: Prompt) async throws(WriterError) -> String {
        try await run(review: nil, note: true) { _ in prompt }.text
    }

    private struct Search: Sendable {
        let prompt: Prompt?
        let start: ContinuousClock.Instant
        let end: ContinuousClock.Instant
    }

    @concurrent private static func prepare(_ body: (@Sendable () -> Prompt?)?) async -> Search? {
        guard let body, !Task.isCancelled else { return nil }
        let start = ContinuousClock.now
        return Search(prompt: body(), start: start, end: .now)
    }

    private func run(
        review: Prompt?, note: Bool = false, preparing: (@Sendable () -> Prompt?)? = nil,
        then: @Sendable (String?) -> Prompt
    )
        async throws(WriterError) -> WrittenMinutes
    {
        guard !Task.isCancelled else { throw .cancelled }
        guard FileManager.default.isExecutableFile(atPath: executable.path),
            FileManager.default.isReadableFile(atPath: model.path)
        else { throw .connectionFailed("missingLocalRuntime") }

        let port = Int.random(in: 49152...65535)
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1"), let endpoint = LocalEndpoint(url)
        else { throw .endpointNotLocal }
        let token = UUID().uuidString
        let alias = "minutes-" + UUID().uuidString
        let server = Process()
        server.executableURL = executable
        server.arguments =
            [
                "-m", model.path, "--alias", alias, "--host", "127.0.0.1", "--port", String(port),
                "-ngl", "all", "-np", "1", "-c", "32768", "-fa", "on",
                "--reasoning", "off", "--cache-ram", "0", "--no-slots", "--temp", "0.3", "--top-p", "0.95",
                "--top-k", "64", "-ctk", "q8_0", "-ctv", "q8_0",
            ]
        // ユーザー環境のプロキシ、モデル取得、別ポートなどの設定は引き継がない。
        server.environment = ["LLAMA_API_KEY": token, "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        server.currentDirectoryURL = executable.deletingLastPathComponent()
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        // 終了の知らせは起動の前に受け口を付ける（すぐ落ちた場合も取りこぼさない）。
        let exit = ProcessExit()
        server.terminationHandler = { _ in exit.markExited() }
        let session = makeSession(alias, token)
        defer { session.invalidateAndCancel() }
        let began = ContinuousClock.now
        do { try server.run() } catch { throw .connectionFailed("startFailed") }
        let watchdog = Self.watch(server)
        let outcome: Result<WrittenMinutes, WriterError>
        do throws(WriterError) {
            async let pending = Self.prepare(preparing)
            try await Self.ready(server, endpoint: endpoint, alias: alias, token: token, session: session)
            let writer = OpenAIStreamWriter(
                endpoint: endpoint, model: alias, token: token,
                maxOutputTokens: note ? Tuning.glossaryNoteTokens : Tuning.maxOutputTokens,
                totalTimeout: note ? Tuning.glossaryReviewTimeout : Tuning.llmTotalTimeout,
                temperature: note ? 0 : nil, session: session)
            let readyAt = ContinuousClock.now
            let startup = readyAt - began
            var reply: String?
            var reviewed: Duration?
            let search = await pending
            guard !Task.isCancelled else { throw .cancelled }
            if let review = search?.prompt ?? review {
                let start = ContinuousClock.now
                let reviewer = OpenAIStreamWriter(
                    endpoint: endpoint, model: alias, token: token, totalTimeout: Tuning.glossaryReviewTimeout,
                    temperature: 0, session: session)
                reply = try? await reviewer.write(review)
                guard !Task.isCancelled else { throw .cancelled }
                reviewed = ContinuousClock.now - start
            }
            let prompt = then(reply)
            var measured = try await writer.writeMeasured(note ? prompt : PromptContext.augment(prompt))
            if let search {
                measured.glossaryOverlap = max(.zero, min(search.end, readyAt) - search.start)
            }
            measured.serverStart = startup
            measured.review = reviewed
            outcome = .success(measured)
        } catch {
            outcome = .failure(error)
        }
        let stopping = ContinuousClock.now
        await Self.stop(server, exit: exit)
        watchdog?.dismiss()
        var result = try outcome.get()
        result.serverStop = ContinuousClock.now - stopping
        return result
    }

    /// アプリが生成中に終わっても、サーバーを残さない。見張り役を始められなくても、議事録は作る。
    private static func watch(_ server: Process) -> ServerWatchdog? {
        do {
            return try ServerWatchdog(server: server.processIdentifier)
        } catch {
            Logger(subsystem: AppIdentity.bundleIdentifier, category: "minutes").error("llm_server_watchdog_failed")
            return nil
        }
    }

    /// 別の待受先が同じポートを使用している場合、会議本文を渡す前に失敗させる。
    private static func ready(
        _ server: Process, endpoint: LocalEndpoint, alias: String, token: String,
        session: URLSession
    ) async throws(WriterError) {
        let deadline = ContinuousClock.now + .seconds(120)
        var probe = URLRequest(url: endpoint.chatCompletionsURL)
        probe.httpMethod = "POST"
        probe.setValue("application/json", forHTTPHeaderField: "Content-Type")
        probe.httpBody = Data("{}".utf8)
        probe.timeoutInterval = 2
        while server.isRunning && ContinuousClock.now < deadline {
            guard !Task.isCancelled else { throw .cancelled }
            // 認証が実際に必要なことを確認してから、起動ごとに異なるモデル名で照合する。
            if let (_, response) = try? await session.data(for: probe),
                let http = response as? HTTPURLResponse, http.statusCode != 503
            {
                guard http.statusCode == 401 else { throw .connectionFailed("authenticationRequired") }
                var authorized = URLRequest(url: endpoint.baseURL.appendingPathComponent("models"))
                authorized.timeoutInterval = 2
                authorized.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                if let (data, reply) = try? await session.data(for: authorized),
                    let reply = reply as? HTTPURLResponse, reply.statusCode != 503
                {
                    guard reply.statusCode == 200, matches(data, alias: alias), server.isRunning else {
                        throw .connectionFailed("unexpectedServer")
                    }
                    return
                }
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { throw .cancelled }
        }
        throw .connectionFailed("serverUnavailable")
    }

    static func matches(_ data: Data, alias: String) -> Bool {
        struct Models: Decodable {
            struct Item: Decodable { let id: String }
            let data: [Item]
        }
        return (try? JSONDecoder().decode(Models.self, from: data))?.data.map(\.id) == [alias]
    }

    /// 止め方の結果（テストとログのため）。
    enum StopResult: Equatable {
        /// 止める前に終わっていた。
        case alreadyExited
        /// 終了の合図で終わった。
        case terminated
        /// 強制終了で終わった。
        case killed
        /// 強制終了のあとも知らせが来なかった。待つのをやめて先へ進む。
        case gaveUp
    }

    /// 子を止めて、終わるのを待つ。親の Task が取り消されていても、子が終わるまでは次の推論を始めない。
    /// 待ち方は `ProcessExit`（`waitUntilExit()` は戻らないことがあった）。
    @discardableResult
    static func stop(
        _ server: Process, exit: ProcessExit, terminateGrace: Duration = Tuning.llmServerTerminateGrace,
        killGrace: Duration = Tuning.childProcessKillGrace
    ) async -> StopResult {
        guard !exit.hasExited else { return .alreadyExited }
        server.terminate()
        if await exit.wait(timeout: terminateGrace) { return .terminated }
        _ = Darwin.kill(server.processIdentifier, SIGKILL)
        if await exit.wait(timeout: killGrace) { return .killed }
        Logger(subsystem: AppIdentity.bundleIdentifier, category: "minutes").fault("llm_server_stop_gave_up")
        return .gaveUp
    }
}
