import Darwin
import Foundation
import MinutesCore
import os

/// 自分が起動した同梱サーバーにだけ送る。生成が終わるまでを HeavyWorkGate の管理下に置く。
package struct ManagedMinutesWriter: PreparingMinutesWriter {
    private let executable: URL
    private let model: URL
    private let pickPort: @Sendable (Set<Int>) -> Int
    private let bindGrace: Duration
    private let makeSession: @Sendable (String, String) -> URLSession

    package init(executable: URL, model: URL) {
        self.init(executable: executable, model: model, makeSession: { _, _ in OpenAIStreamWriter.makeSession() })
    }

    /// `pickPort` には、もう試したポートを渡す。
    init(
        executable: URL, model: URL, pickPort: @escaping @Sendable (Set<Int>) -> Int = Self.randomPort,
        bindGrace: Duration = Tuning.llmServerBindGrace,
        makeSession: @escaping @Sendable (String, String) -> URLSession
    ) {
        self.makeSession = makeSession
        self.pickPort = pickPort
        self.bindGrace = bindGrace
        self.executable = executable
        self.model = model
    }

    package func write(_ prompt: Prompt) async throws(WriterError) -> String {
        try await writeMeasured(prompt).text
    }

    package func writeMeasured(_ prompt: Prompt) async throws(WriterError) -> WrittenMinutes {
        try await run(review: nil) { _ in prompt }
    }

    /// 判定と議事録を、1 回起動したサーバーで続けて行う。
    package func writeMeasured(review: Prompt, then: @Sendable (String?) -> Prompt) async throws(WriterError)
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

        // 用語の検索は 1 回だけ。サーバーを起動し直しても、続きを使う。
        async let pending = Self.prepare(preparing)
        let began = ContinuousClock.now
        let server = try await start()
        let outcome: Result<WrittenMinutes, WriterError>
        do throws(WriterError) {
            let writer = OpenAIStreamWriter(
                endpoint: server.endpoint, model: server.alias, token: server.token,
                maxOutputTokens: note ? Tuning.glossaryNoteTokens : Tuning.maxOutputTokens,
                totalTimeout: note ? Tuning.glossaryReviewTimeout : Tuning.llmTotalTimeout,
                temperature: note ? 0 : nil, session: server.session)
            let readyAt = ContinuousClock.now
            let startup = readyAt - began
            var reply: String?
            var reviewed: Duration?
            let search = await pending
            guard !Task.isCancelled else { throw .cancelled }
            if let review = search?.prompt ?? review {
                let start = ContinuousClock.now
                let reviewer = OpenAIStreamWriter(
                    endpoint: server.endpoint, model: server.alias, token: server.token,
                    totalTimeout: Tuning.glossaryReviewTimeout, temperature: 0, session: server.session)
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
        await server.stop()
        var result = try outcome.get()
        result.serverStop = ContinuousClock.now - stopping
        return result
    }

    /// 起動したサーバーと、その起動にだけ使う別名・トークン・通信。
    private struct Server {
        let process: Process
        let exit: ProcessExit
        let bindFailure: ServerBindFailure
        let watchdog: ServerWatchdog?
        let session: URLSession
        let endpoint: LocalEndpoint
        let alias: String
        let token: String

        func stop() async {
            await ManagedMinutesWriter.stop(process, exit: exit)
            watchdog?.dismiss()
            session.invalidateAndCancel()
        }

        /// ポートを取れずに自分から終わったか。先客が答えて照合に落ちたときは、まだ起動の途中のことがあるので、終わるのを待つ。
        func failedToBind(within grace: Duration) async -> Bool {
            let deadline = ContinuousClock.now + grace
            while !exit.hasExited, ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            }
            guard exit.hasExited else { return false }
            return await bindFailure.detected()
        }
    }

    /// サーバーを起動し、自分が起動したものだと確かめて返す。ここではまだ本文を渡さない。
    /// ほかのプログラムが使っているポートを引いて終わったときだけ、別のポートで起動し直す。
    /// モデルの読み込みの失敗と取り消しでは、やり直さない。
    private func start() async throws(WriterError) -> Server {
        var tried = Set<Int>()
        while true {
            let port = pickPort(tried)
            tried.insert(port)
            let server = try launch(port: port)
            do throws(WriterError) {
                try await Self.ready(server)
                return server
            } catch {
                let collided = await server.failedToBind(within: bindGrace)
                await server.stop()
                guard !Task.isCancelled else { throw .cancelled }
                guard collided else { throw error }
                let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "minutes")
                logger.notice("llm_server_port_in_use attempt=\(tried.count, privacy: .public)")
                guard tried.count < Tuning.llmServerStartAttempts else { throw error }
            }
        }
    }

    /// 一時的な用途の範囲から選ぶ。ほかのサーバーが決まって使う 8080・8081・9876 は、この範囲に入らない。
    static func randomPort(excluding tried: Set<Int>) -> Int {
        var port: Int
        repeat { port = Int.random(in: 49152...65535) } while tried.contains(port)
        return port
    }

    /// 別名とトークンは起動のたびに作り直す（前の起動で、先客にトークンを見せていることがあるため）。
    private func launch(port: Int) throws(WriterError) -> Server {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1"), let endpoint = LocalEndpoint(url)
        else { throw .endpointNotLocal }
        let token = UUID().uuidString
        let alias = "minutes-" + UUID().uuidString
        let process = Process()
        process.executableURL = executable
        process.arguments =
            [
                "-m", model.path, "--alias", alias, "--host", "127.0.0.1", "--port", String(port),
                "-ngl", "all", "-np", "1", "-c", "32768", "-fa", "on",
                "--reasoning", "off", "--cache-ram", "0", "--no-slots", "--temp", "0.3", "--top-p", "0.95",
                "--top-k", "64", "-ctk", "q8_0", "-ctv", "q8_0",
            ]
        // ユーザー環境のプロキシ、モデル取得、別ポートなどの設定は引き継がない。
        process.environment = ["LLAMA_API_KEY": token, "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        process.currentDirectoryURL = executable.deletingLastPathComponent()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        // 終了の知らせは起動の前に受け口を付ける（すぐ落ちた場合も取りこぼさない）。
        let exit = ProcessExit()
        process.terminationHandler = { _ in exit.markExited() }
        do { try process.run() } catch { throw .connectionFailed("startFailed") }
        let bindFailure = ServerBindFailure()
        bindFailure.watch(errors)
        return Server(
            process: process, exit: exit, bindFailure: bindFailure, watchdog: Self.watch(process),
            session: makeSession(alias, token), endpoint: endpoint, alias: alias, token: token)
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
    private static func ready(_ server: Server) async throws(WriterError) {
        let deadline = ContinuousClock.now + .seconds(120)
        var probe = URLRequest(url: server.endpoint.chatCompletionsURL)
        probe.httpMethod = "POST"
        probe.setValue("application/json", forHTTPHeaderField: "Content-Type")
        probe.httpBody = Data("{}".utf8)
        probe.timeoutInterval = 2
        while server.process.isRunning && ContinuousClock.now < deadline {
            guard !Task.isCancelled else { throw .cancelled }
            // 認証が実際に必要なことを確認してから、起動ごとに異なるモデル名で照合する。
            if let (_, response) = try? await server.session.data(for: probe),
                let http = response as? HTTPURLResponse, http.statusCode != 503
            {
                guard http.statusCode == 401 else { throw .connectionFailed("authenticationRequired") }
                var authorized = URLRequest(url: server.endpoint.baseURL.appendingPathComponent("models"))
                authorized.timeoutInterval = 2
                authorized.setValue("Bearer " + server.token, forHTTPHeaderField: "Authorization")
                if let (data, reply) = try? await server.session.data(for: authorized),
                    let reply = reply as? HTTPURLResponse, reply.statusCode != 503
                {
                    guard reply.statusCode == 200, matches(data, alias: server.alias), server.process.isRunning else {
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
