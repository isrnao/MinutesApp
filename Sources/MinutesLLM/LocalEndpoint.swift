import Foundation

/// 議事録を書く LLM の送り先。会議のデータを外に出さないため、127.0.0.1 だけを受け付ける
/// （設定で別の URL を入れられても、ここで止める）。
package struct LocalEndpoint: Sendable, Equatable {
    /// `…/v1` までの URL。
    package let baseURL: URL

    /// 127.0.0.1 の http だけを受け付ける。`localhost` も名前の解決で外に出うるので受け付けない。
    package init?(_ url: URL) {
        guard url.scheme == "http", url.host() == "127.0.0.1", url.user() == nil else { return nil }
        self.baseURL = url
    }

    /// OpenAI 互換の `chat/completions` の URL。
    package var chatCompletionsURL: URL {
        baseURL.appendingPathComponent("chat/completions")
    }
}
