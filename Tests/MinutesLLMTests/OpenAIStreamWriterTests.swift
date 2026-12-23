import Foundation
import MinutesCore
import Testing
import os

@testable import MinutesLLM

/// 通信を差し替える URLProtocol。URL の path ごとに、返す手順を登録する。
/// ネットにも 127.0.0.1 にも出ない（URL の読み込みの仕組みの中で完結する）。
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    enum Step: Sendable {
        case status(Int)
        case data(String)
        case wait(Duration)
        case finish
        /// 何も送らずに止まる（打ち切りの試験）。
        case hang
    }

    // @unchecked Sendable: 登録簿はロックで守る。URLProtocol の実体は URL の読み込みの仕組みが 1 つのスレッドから使う。
    private static let scripts = OSAllocatedUnfairLock(initialState: [String: [Step]]())

    static func register(_ id: String, _ steps: [Step]) {
        scripts.withLock { $0[id] = steps }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let id = url.query() else { return }
        let steps = Self.scripts.withLock { $0[id] } ?? [.status(404), .finish]
        let protocolInstance = UnsafeSendable(self)
        Thread.detachNewThread {
            let this = protocolInstance.value
            for step in steps {
                switch step {
                case .status(let code):
                    let response = HTTPURLResponse(
                        url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
                    this.client?.urlProtocol(this, didReceive: response, cacheStoragePolicy: .notAllowed)
                case .data(let text):
                    this.client?.urlProtocol(this, didLoad: Data(text.utf8))
                case .wait(let duration):
                    let parts = duration.components
                    Thread.sleep(forTimeInterval: Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
                case .finish:
                    this.client?.urlProtocolDidFinishLoading(this)
                case .hang:
                    return
                }
            }
        }
    }

    override func stopLoading() {}
}

/// テストの中だけで、スレッドをまたいで URLProtocol を渡すための包み。
struct UnsafeSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

@Suite struct OpenAIStreamWriterTests {
    private func writer(
        _ id: String, idle: Duration = .seconds(5), total: Duration = .seconds(10)
    ) throws -> OpenAIStreamWriter {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let url = try #require(URL(string: "http://127.0.0.1:18999/v1?\(id)"))
        let endpoint = try #require(LocalEndpoint(url))
        return OpenAIStreamWriter(
            endpoint: endpoint, model: "m", maxOutputTokens: 123, idleTimeout: idle, totalTimeout: total,
            session: URLSession(configuration: configuration))
    }

    private func sse(_ content: String?, finish: String? = nil) -> String {
        var delta = "{}"
        if let content { delta = #"{"content":"\#(content)"}"# }
        let reason = finish.map { #""\#($0)""# } ?? "null"
        return #"data: {"choices":[{"delta":\#(delta),"finish_reason":\#(reason)}]}"# + "\n\n"
    }

    private let prompt = Prompt(system: "S", user: "U")

    @Test func firstContentExcludesEmptyDeltas() async throws {
        let id = "first-content"
        StubURLProtocol.register(
            id,
            [
                .status(200), .data(sse("")), .data(sse(" ")), .wait(.milliseconds(35)),
                .data(sse("本文")), .wait(.milliseconds(25)), .data(sse(nil, finish: "stop")), .finish,
            ])
        let result = try await writer(id).writeMeasured(prompt)
        #expect(result.text == "本文")
        #expect(try #require(result.firstContent) >= .milliseconds(30))
        // URLSession が複数の data をまとめて渡すと本文と終端はほぼ同時に届く。
        #expect(try #require(result.remaining) >= .zero)
    }

    @Test func requestBodyMatchesCurrentApp() throws {
        let request = try writer("body").makeRequest(prompt)
        let body = try #require(request.httpBody)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(Set(object.keys) == ["model", "messages", "stream", "max_tokens"])
        #expect(object["stream"] as? Bool == true)
        #expect(object["max_tokens"] as? Int == 123)
        let messages = try #require(object["messages"] as? [[String: String]])
        #expect(messages == [["role": "system", "content": "S"], ["role": "user", "content": "U"]])
        #expect(request.url?.path() == "/v1/chat/completions")
        #expect(request.timeoutInterval == 5)
    }

    @Test(
        arguments: [
            (#"data: {"choices":[{"delta":{"content":"あ"},"finish_reason":null}]}"#, "あ", nil),
            (#"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#, nil, "stop"),
            ("data: [DONE]", nil, nil),
            (": keep-alive", nil, nil),
            (#"data: {"choices":[{"delta":{"role":"assistant"}}]}"#, nil, nil),
        ] as [(String, String?, String?)])
    func parsesSSELines(_ line: String, _ content: String?, _ finish: String?) {
        let chunk = OpenAIStreamWriter.parseSSELine(line)
        #expect(chunk?.content == content)
        #expect(chunk?.finishReason == finish)
    }

    @Test func joinsStreamAndTrims() async throws {
        StubURLProtocol.register(
            "ok",
            [.status(200), .data(sse(#"\n# 議事録"#)), .data(sse(#"\n本文\n"#)), .data(sse(nil, finish: "stop")), .finish])
        #expect(try await writer("ok").write(prompt) == "# 議事録\n本文")
    }

    @Test func truncatedOutputFails() async throws {
        StubURLProtocol.register(
            "length", [.status(200), .data(sse("途中")), .data(sse(nil, finish: "length")), .finish])
        let w = try writer("length")
        await #expect(throws: WriterError.truncated) { try await w.write(prompt) }
    }

    @Test func httpErrorAndEmptyResponseFail() async throws {
        StubURLProtocol.register("500", [.status(500), .data("boom"), .finish])
        let w = try writer("500")
        await #expect(throws: WriterError.httpStatus(500)) { try await w.write(prompt) }
        StubURLProtocol.register("empty", [.status(200), .data(sse("  ")), .data(sse(nil, finish: "stop")), .finish])
        let emptyWriter = try writer("empty")
        await #expect(throws: WriterError.emptyResponse) { try await emptyWriter.write(prompt) }
    }

    @Test func totalTimeoutStopsTricklingStream() async throws {
        let trickle = (0..<50).flatMap { _ in [StubURLProtocol.Step.data(sse("a")), .wait(.milliseconds(100))] }
        StubURLProtocol.register("trickle", [.status(200)] + trickle + [.finish])
        let w = try writer("trickle", total: .milliseconds(500))
        await #expect(throws: WriterError.totalTimeout) { try await w.write(prompt) }
    }

    @Test func idleTimeoutStopsSilentServer() async throws {
        StubURLProtocol.register("hang", [.status(200), .hang])
        let w = try writer("hang", idle: .milliseconds(500), total: .seconds(3))
        await #expect(throws: WriterError.self) { try await w.write(prompt) }
    }

    @Test func refusesNonLocalEndpoint() {
        #expect(LocalEndpoint(URL(string: "https://example.com/v1")!) == nil)
    }

    @Test func disconnectedStreamIsNotASuccessfulDocument() async throws {
        StubURLProtocol.register("partial", [.status(200), .data(sse("途中")), .finish])
        let w = try writer("partial")
        await #expect(throws: WriterError.truncated) { try await w.write(prompt) }
    }

    @Test func refusesUnrelatedServerAndMissingHelper() async {
        let response = Data(#"{"data":[{"id":"minutes-test"}]}"#.utf8)
        #expect(ManagedMinutesWriter.matches(response, alias: "minutes-test"))
        #expect(!ManagedMinutesWriter.matches(response, alias: "other"))
        #expect(!ManagedMinutesWriter.matches(Data(), alias: "minutes-test"))
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let writer = ManagedMinutesWriter(executable: path, model: path)
        await #expect(throws: WriterError.connectionFailed("missingLocalRuntime")) { try await writer.write(prompt) }
    }
}
