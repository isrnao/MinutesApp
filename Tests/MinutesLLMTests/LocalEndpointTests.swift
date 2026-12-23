import Foundation
import Testing

@testable import MinutesLLM

@Suite struct LocalEndpointTests {
    @Test(arguments: [
        "http://127.0.0.1:8081/v1",
        "http://127.0.0.1:18081/v1",
    ])
    func acceptsLoopback(_ text: String) throws {
        let url = try #require(URL(string: text))
        #expect(LocalEndpoint(url) != nil)
    }

    @Test(arguments: [
        "https://api.openai.com/v1",  // 外部
        "http://localhost:8081/v1",  // 名前の解決を経る
        "http://192.168.0.10:8081/v1",  // 別の機械
        "https://127.0.0.1:8081/v1",  // 中継は http だけで待つ
        "http://user@127.0.0.1:8081/v1",  // 認証の情報を URL に入れない
    ])
    func rejectsAnythingElse(_ text: String) throws {
        let url = try #require(URL(string: text))
        #expect(LocalEndpoint(url) == nil)
    }

    @Test func chatCompletionsURL() throws {
        let url = try #require(URL(string: "http://127.0.0.1:53214/v1"))
        let endpoint = try #require(LocalEndpoint(url))
        #expect(
            endpoint.chatCompletionsURL.absoluteString
                == "http://127.0.0.1:53214/v1/chat/completions"
        )
    }
}
