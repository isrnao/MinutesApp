import Foundation
import MinutesCore
import os

/// OpenAI 互換の `chat/completions` に、ストリームで依頼して議事録を受け取る。
///
/// - 送り先は 127.0.0.1 だけ（`LocalEndpoint`）。
/// - body は `model`・`messages`・`stream: true`・`max_tokens`。温度などは送らない（llama-server の設定が使われる）。
///   用語の判定だけは、毎回同じ答えになるように温度 0 を送る。
/// - 何も届かない状態が `idleTimeout` 続くか、合計 `totalTimeout` たったら打ち切る。
/// - `finish_reason == "length"`（出力の上限で切れた）は失敗にする。結果は前後の空白を除く。
package struct OpenAIStreamWriter: MinutesWriting {
    private let endpoint: LocalEndpoint
    private let model: String
    private let token: String?
    private let maxOutputTokens: Int
    private let idleTimeout: Duration
    private let totalTimeout: Duration
    private let temperature: Double?
    private let session: URLSession
    private let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "minutes")

    package init(
        endpoint: LocalEndpoint,
        model: String,
        token: String? = nil,
        maxOutputTokens: Int = Tuning.maxOutputTokens,
        idleTimeout: Duration = Tuning.llmIdleTimeout,
        totalTimeout: Duration = Tuning.llmTotalTimeout,
        temperature: Double? = nil,
        session: URLSession? = nil
    ) {
        self.endpoint = endpoint
        self.model = model
        self.token = token
        self.maxOutputTokens = maxOutputTokens
        self.idleTimeout = idleTimeout
        self.totalTimeout = totalTimeout
        self.temperature = temperature
        self.session = session ?? Self.makeSession()
    }

    /// 本番のセッション。キャッシュもクッキーも持たない（会議の中身をディスクに残さない）。
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.waitsForConnectivity = false
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }

    package func write(_ prompt: Prompt) async throws(WriterError) -> String {
        try await writeMeasured(prompt).text
    }

    package func writeMeasured(_ prompt: Prompt) async throws(WriterError) -> WrittenMinutes {
        let request: URLRequest
        do {
            request = try makeRequest(prompt)
        } catch {
            throw .malformedResponse
        }
        let totalTimeout = self.totalTimeout
        do {
            return try await withThrowingTaskGroup(of: WrittenMinutes?.self) { group in
                group.addTask { try await self.stream(request) }
                // 少しずつ届き続ける相手は、無通信の打ち切りでは止まらないので、合計の時間でも打ち切る。
                group.addTask {
                    try await Task.sleep(for: totalTimeout)
                    return nil
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let text = first else { throw WriterError.totalTimeout }
                return text
            }
        } catch let error as WriterError {
            logger.error("minutes_writer_failed reason=\(String(describing: error), privacy: .public)")
            throw error
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .connectionFailed(String(describing: type(of: error)))
        }
    }

    package func makeRequest(_ prompt: Prompt) throws -> URLRequest {
        var request = URLRequest(url: endpoint.chatCompletionsURL)
        request.httpMethod = "POST"
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // URLRequest の timeoutInterval は、データが届かない時間の上限として働く。
        request.timeoutInterval = Self.seconds(idleTimeout)
        request.httpBody = try JSONEncoder().encode(
            ChatRequest(
                model: model,
                messages: [.init(role: "system", content: prompt.system), .init(role: "user", content: prompt.user)],
                stream: true,
                maxTokens: maxOutputTokens,
                temperature: temperature
            ))
        return request
    }

    private func stream(_ request: URLRequest) async throws -> WrittenMinutes {
        let start = ContinuousClock.now
        var first: ContinuousClock.Instant?
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw WriterError.idleTimeout
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WriterError.connectionFailed(String(describing: type(of: error)))
        }
        guard let http = response as? HTTPURLResponse else { throw WriterError.malformedResponse }
        guard (200...299).contains(http.statusCode) else { throw WriterError.httpStatus(http.statusCode) }

        var parts: [String] = []
        var finishReason: String?
        do {
            for try await line in bytes.lines {
                guard let chunk = Self.parseSSELine(line) else { continue }
                if let content = chunk.content, !content.isEmpty {
                    if first == nil && !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        first = .now
                    }
                    parts.append(content)
                }
                finishReason = chunk.finishReason ?? finishReason
            }
        } catch let error as URLError where error.code == .timedOut {
            throw WriterError.idleTimeout
        }
        guard finishReason == "stop" else { throw WriterError.truncated }
        let text = parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first, !text.isEmpty else { throw WriterError.emptyResponse }
        var result = WrittenMinutes(text: text)
        result.firstContent = first - start
        result.remaining = ContinuousClock.now - first
        return result
    }

    package struct SSEChunk: Equatable {
        package let content: String?
        package let finishReason: String?
    }

    /// `data:` の 1 行を読む。本文も終わりの理由も無い行（`[DONE]` など）は nil。
    package static func parseSSELine(_ line: String) -> SSEChunk? {
        guard let payload = line.wholeMatch(of: /\s*data:\s*(\{.*\})\s*/)?.output.1,
            let event = try? JSONDecoder().decode(StreamChunk.self, from: Data(payload.utf8)),
            let choice = event.choices.first, choice.delta?.content != nil || choice.finishReason != nil
        else { return nil }
        return SSEChunk(content: choice.delta?.content, finishReason: choice.finishReason)
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}

private struct ChatRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }

    let model: String
    let messages: [Message]
    let stream: Bool
    let maxTokens: Int
    /// 議事録では送らない（nil なら欄ごと出ない）。用語の判定だけ 0 にする。
    let temperature: Double?

    enum CodingKeys: String, CodingKey {
        case model, messages, stream, temperature
        case maxTokens = "max_tokens"
    }
}

private struct StreamChunk: Decodable {
    struct Choice: Decodable {
        struct Delta: Decodable {
            let content: String?
        }

        let delta: Delta?
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case delta
            case finishReason = "finish_reason"
        }
    }

    let choices: [Choice]
}

/// 会議の本文や認証情報を別のサーバーへ転送しない。
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
