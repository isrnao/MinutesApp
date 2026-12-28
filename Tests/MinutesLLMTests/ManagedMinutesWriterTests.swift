import Foundation
import MinutesCore
import Testing
import os

@testable import MinutesLLM

/// 子の生存期間は実プロセスで確認し、通信だけをURLProtocolで差し替える。
private final class ServerStub: URLProtocol, @unchecked Sendable {
    struct State {
        var alias = ""
        var key = ""
        var steps = [String]()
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
                return (401, "")
            }
            guard auth == "Bearer " + state.key else { return (403, "") }
            if url.path == "/v1/models" {
                state.steps.append("models")
                return (200, "{\"data\":[{\"id\":\"\(state.alias)\"}]}")
            }
            state.steps.append("generate")
            return (200, "data: {\"choices\":[{\"delta\":{\"content\":\"成功\"},\"finish_reason\":\"stop\"}]}\n\n")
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
        let writer = ManagedMinutesWriter(executable: helper, model: helper) { alias, key in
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
}
