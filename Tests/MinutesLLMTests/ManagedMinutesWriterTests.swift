import Darwin
import Foundation
import MinutesCore
import Testing
import os

@testable import MinutesLLM

/// 子の生存期間は実プロセスで確認し、通信だけをURLProtocolで差し替える。
private final class ServerStub: URLProtocol, @unchecked Sendable {
    /// ポートで待っている相手。
    enum Peer: CaseIterable {
        /// 自分が起動したサーバー。
        case own
        /// 答えない先客（HTTP のサーバーではない）。
        case silent
        /// 認証の要らない先客。
        case open
        /// 認証は要るが、別のモデルを出している先客。
        case lookalike
    }
    struct State {
        var alias = ""
        var key = ""
        var steps = [String]()
        var peer = Peer.own
        var generateStatus = 200
        /// 本文を受け取ったポート。
        var receivedBody = [Int]()
    }
    static let state = OSAllocatedUnfairLock(initialState: State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let auth = request.value(forHTTPHeaderField: "Authorization")
        let (status, body) = Self.state.withLock { state -> (Int, String) in
            guard url.host() == "127.0.0.1", let port = url.port, port >= 49152 else { return (403, "") }
            if auth == nil {
                state.steps.append("probe")
                return state.peer == .silent ? (0, "") : (state.peer == .open ? 200 : 401, "")
            }
            guard auth == "Bearer " + state.key else { return (403, "") }
            if url.path == "/v1/models" {
                state.steps.append("models")
                return (200, "{\"data\":[{\"id\":\"\(state.peer == .lookalike ? "other" : state.alias)\"}]}")
            }
            state.steps.append("generate")
            state.receivedBody.append(port)
            guard state.generateStatus == 200 else { return (state.generateStatus, "") }
            return (200, "data: {\"choices\":[{\"delta\":{\"content\":\"成功\"},\"finish_reason\":\"stop\"}]}\n\n")
        }
        guard status != 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct ManagedMinutesWriterTests {
    /// このサーバーの見張り役の数。サーバーの番号は、起動した子が書くファイルから読む（書くまで待つ）。
    private static func watchdogs(_ pidFile: URL) throws -> Int {
        var pid = ""
        let deadline = ContinuousClock.now + .seconds(5)
        while pid.isEmpty, ContinuousClock.now < deadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8), text.hasSuffix("\n") {
                pid = String(text.dropLast())
            } else {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        try #require(!pid.isEmpty)
        let search = Process()
        let output = Pipe()
        search.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        search.arguments = ["-f", "server-watchdog \(pid) "]
        search.standardOutput = output
        try search.run()
        let found = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return found.split(separator: "\n").count
    }

    @Test(arguments: [true, false])
    func authenticatesBeforeSendingAndStopsChild(matches: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("test-server")
        let pidFile = dir.appendingPathComponent("pid")
        try Data("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec /bin/sleep 15\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        // 照合に落ちた後、サーバーが衝突で終わるのを待つ時間だけを縮める（この子は終わらない）。
        let writer = ManagedMinutesWriter(executable: helper, model: helper, bindGrace: .milliseconds(100)) {
            alias, key in
            ServerStub.state.withLock { $0 = .init(alias: matches ? alias : "other", key: key) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ServerStub.self]
            return URLSession(configuration: config)
        }
        let prompt = Prompt(system: "Date: 2026-12-13", user: "架空の会議")
        if matches {
            let measurement = try await writer.writeMeasured(prompt)
            #expect(measurement.text == "成功")
            #expect(measurement.serverStart != nil)
            #expect(measurement.firstContent != nil)
            #expect(measurement.remaining != nil)
            #expect(measurement.serverStop != nil)
            #expect(ServerStub.state.withLock { $0.steps } == ["probe", "models", "generate"])
            #expect(measurement.review == nil)
            try? FileManager.default.removeItem(at: pidFile)
            // 用語の判定があっても、サーバーの起動は 1 回のまま。生成のあいだは見張り役が付き、終わると消える。
            let reviewed = try await writer.writeMeasured(review: Prompt(system: "判定", user: "1.")) { reply in
                #expect((try? Self.watchdogs(pidFile)) == 1)
                return Prompt(system: "Date: 2026-12-13", user: reply ?? "失敗")
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while try Self.watchdogs(pidFile) > 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(try Self.watchdogs(pidFile) == 0)
            #expect(reviewed.review != nil)
            #expect(reviewed.glossaryOverlap == nil)
            #expect(ServerStub.state.withLock { $0.steps } == ["probe", "models", "generate", "generate"])
            let none = try await writer.writeMeasured(preparing: { nil }, then: { _ in prompt })
            #expect(none.glossaryOverlap != nil)
            #expect(none.review == nil)
            #expect(ServerStub.state.withLock { $0.steps } == ["probe", "models", "generate"])
            let staged = try await writer.writeMeasured(
                preparing: { prompt },
                then: { reply in
                    #expect(reply == "成功")
                    return prompt
                })
            #expect(staged.review != nil)
            #expect(staged.glossaryOverlap != nil)
            #expect(ServerStub.state.withLock { $0.steps } == ["probe", "models", "generate", "generate"])
        } else {
            await #expect(throws: WriterError.connectionFailed("unexpectedServer")) { try await writer.write(prompt) }
            #expect(ServerStub.state.withLock { $0.steps } == ["probe", "models"])
        }
    }

    /// 偽のサーバー。`failures` 回目の起動までは `message` を標準エラーに書いて終わる。
    private struct FakeServer {
        static let portInUse =
            "0.00.233.336 E srv  start: couldn't bind HTTP server socket, hostname: 127.0.0.1, port: 55555"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        private let picked = OSAllocatedUnfairLock(initialState: [Int]())
        var helper: URL { dir.appendingPathComponent("test-server") }

        init(failures: Int, message: String = portInUse) throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // 終わる前に少し待ち、先客の答えの方が先に届くようにする。
            let script = """
                #!/bin/sh
                echo >> '\(dir.path)/launches'
                if [ "$(wc -l < '\(dir.path)/launches')" -le \(failures) ]; then
                    /bin/sleep 0.2
                    echo "\(message)" >&2
                    exit 1
                fi
                exec /bin/sleep 15

                """
            try Data(script.utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        }

        /// 起動した順のポート。
        var ports: [Int] { picked.withLock { $0 } }

        /// `taken` 回目の起動までは `peer` が、その後は自分のサーバーが答える。
        func writer(
            taken: Int, by peer: ServerStub.Peer, keys: OSAllocatedUnfairLock<[String]>, generateStatus: Int = 200
        )
            -> ManagedMinutesWriter
        {
            ServerStub.state.withLock { $0 = .init() }
            let pickPort: @Sendable (Set<Int>) -> Int = { [picked] tried in
                let port = ManagedMinutesWriter.randomPort(excluding: tried)
                picked.withLock { $0.append(port) }
                return port
            }
            return ManagedMinutesWriter(executable: helper, model: helper, pickPort: pickPort) { alias, key in
                let launches = keys.withLock { keys in
                    keys += [alias, key]
                    return keys.count / 2
                }
                ServerStub.state.withLock { state in
                    state = .init(
                        alias: alias, key: key, peer: launches <= taken ? peer : .own, generateStatus: generateStatus,
                        receivedBody: state.receivedBody)
                }
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [ServerStub.self]
                return URLSession(configuration: config)
            }
        }

        func remove() { try? FileManager.default.removeItem(at: dir) }
    }

    private let prompt = Prompt(system: "Date: 2026-12-13", user: "架空の会議")

    @Test(arguments: [ServerStub.Peer.silent, .open, .lookalike])
    private func restartsOnAnotherPortWhenTaken(peer: ServerStub.Peer) async throws {
        let server = try FakeServer(failures: 1)
        defer { server.remove() }
        let keys = OSAllocatedUnfairLock(initialState: [String]())
        let searches = OSAllocatedUnfairLock(initialState: 0)
        let writer = server.writer(taken: 1, by: peer, keys: keys)
        let prompt = prompt
        let result = try await writer.writeMeasured(
            preparing: {
                searches.withLock { $0 += 1 }
                return nil
            }, then: { _ in prompt })
        #expect(result.text == "成功")
        let ports = server.ports
        #expect(ports.count == 2)
        #expect(Set(ports).count == 2)
        // 本文は、照合の済んだ 2 回目のサーバーにだけ渡る。照合は 2 回目も省かない。
        #expect(ServerStub.state.withLock { $0.receivedBody } == [ports.last])
        #expect(ServerStub.state.withLock { $0.steps } == ["probe", "models", "generate"])
        // 別名とトークンは使い回さない。用語の検索はやり直さない。
        #expect(Set(keys.withLock { $0 }).count == 4)
        #expect(searches.withLock { $0 } == 1)
    }

    @Test func givesUpWhenEveryPortIsTaken() async throws {
        let server = try FakeServer(failures: .max)
        defer { server.remove() }
        let keys = OSAllocatedUnfairLock(initialState: [String]())
        let writer = server.writer(taken: .max, by: .silent, keys: keys)
        let prompt = prompt
        await #expect(throws: WriterError.connectionFailed("serverUnavailable")) { try await writer.write(prompt) }
        let ports = server.ports
        #expect(ports.count == Tuning.llmServerStartAttempts)
        #expect(Set(ports).count == ports.count)
        #expect(ServerStub.state.withLock { $0.receivedBody }.isEmpty)
    }

    @Test func doesNotRestartWhenModelFailsToLoad() async throws {
        let server = try FakeServer(failures: 1, message: "0.00.083.057 E srv  exiting due to model loading error")
        defer { server.remove() }
        let keys = OSAllocatedUnfairLock(initialState: [String]())
        let writer = server.writer(taken: 1, by: .silent, keys: keys)
        let prompt = prompt
        await #expect(throws: WriterError.connectionFailed("serverUnavailable")) { try await writer.write(prompt) }
        #expect(server.ports.count == 1)
    }

    @Test func doesNotRestartAfterGenerationBegins() async throws {
        let server = try FakeServer(failures: 0)
        defer { server.remove() }
        let keys = OSAllocatedUnfairLock(initialState: [String]())
        let writer = server.writer(taken: 0, by: .own, keys: keys, generateStatus: 500)
        let prompt = prompt
        await #expect(throws: WriterError.httpStatus(500)) { try await writer.write(prompt) }
        #expect(server.ports.count == 1)
        #expect(ServerStub.state.withLock { $0.receivedBody }.count == 1)
    }

    /// 先客が答えた後、サーバーが終わるのを待っている間の取り消し。待ち切らずに終わり、起動し直さない。
    @Test func cancellationDoesNotRestart() async throws {
        let server = try FakeServer(failures: 0)
        defer { server.remove() }
        let keys = OSAllocatedUnfairLock(initialState: [String]())
        let writer = server.writer(taken: 1, by: .open, keys: keys)
        let prompt = prompt
        let start = ContinuousClock.now
        let task = Task { try await writer.write(prompt) }
        while ServerStub.state.withLock({ $0.steps }).isEmpty, ContinuousClock.now - start < .seconds(5) {
            try await Task.sleep(for: .milliseconds(20))
        }
        task.cancel()
        await #expect(throws: WriterError.cancelled) { try await task.value }
        #expect(ContinuousClock.now - start < Tuning.llmServerBindGrace)
        #expect(server.ports.count == 1)
    }

    @Test func findsBindFailureSplitAcrossReads() {
        let message = Data(FakeServer.portInUse.utf8)
        for cut in 1..<message.count {
            let failure = ServerBindFailure()
            failure.receive(message.prefix(cut))
            failure.receive(message.suffix(from: cut))
            #expect(failure.found)
        }
    }

    @Test func randomPortsAvoidTriedAndReservedOnes() {
        let tried = Set(49152..<65535)
        #expect(ManagedMinutesWriter.randomPort(excluding: tried) == 65535)
        for _ in 0..<1_000 { #expect((49152...65535).contains(ManagedMinutesWriter.randomPort(excluding: []))) }
    }

    /// 同梱のサーバーの場所（組み立て用の素材。無ければ試さない）。
    private static let bundledServer = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".mac-local/transfer/llama/llama-server")

    /// 本物のサーバーで、衝突の文が変わっていないことと、モデルの読み込みの失敗ではやり直さないことを確かめる。
    /// モデルは壊れたファイルなので、メモリは使わない。1 回目は使用中のポート、2 回目は空いたポートでモデルを読めずに終わる。
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: bundledServer.path)))
    func bundledServerReportsTakenPort() async throws {
        let model = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("not a model".utf8).write(to: model)
        defer { try? FileManager.default.removeItem(at: model) }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        try #require(listener >= 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 5) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        try #require(bound)
        let taken = Int(UInt16(bigEndian: address.sin_port))
        let picked = OSAllocatedUnfairLock(initialState: [Int]())
        let writer = ManagedMinutesWriter(
            executable: Self.bundledServer, model: model,
            pickPort: { tried in
                let port = tried.isEmpty ? taken : ManagedMinutesWriter.randomPort(excluding: tried)
                picked.withLock { $0.append(port) }
                return port
            }, makeSession: { _, _ in OpenAIStreamWriter.makeSession() })
        let prompt = prompt
        await #expect(throws: WriterError.connectionFailed("serverUnavailable")) { try await writer.write(prompt) }
        #expect(picked.withLock { $0 }.count == 2)
    }
}
