import Foundation
import MinutesCore
import os

/// 議事録サーバーの標準エラーを読み捨てながら、待ち受けのポートを取れずに終わったかだけを覚える。
///
/// ポートの衝突とモデルの読み込みの失敗は、終了コードがどちらも 1 で、終わるまでの時間でも見分けられない。
/// 違いは標準エラーにだけ出る。サーバーの出力はファイルにもログにも残さず、手元に置くのも探す文の長さまでにする。
final class ServerBindFailure: Sendable {
    /// ポートを取れなかったときに llama-server が書く文。サーバーを新しくしたら、同じ文のままかをテストで確かめる。
    static let message = Data("couldn't bind HTTP server socket".utf8)

    private struct State {
        /// まだ照合し終えていない末尾（文が 2 回に分かれて届いた場合のため）。
        var tail = Data()
        var found = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// 標準エラーの終わり。待ち方が子の終了と同じなので `ProcessExit` を使う。
    private let ended = ProcessExit()

    /// サーバーを起動した後に呼ぶ（起動できなかったときは、パイプの終わりが届かないため）。サーバーが終わると読むのをやめる。
    func watch(_ pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                self.ended.markExited()
                return
            }
            self.receive(chunk)
        }
    }

    func receive(_ chunk: Data) {
        state.withLock { state in
            guard !state.found else { return }
            let seen = state.tail + chunk
            state.found = seen.range(of: Self.message) != nil
            state.tail = state.found ? Data() : Data(seen.suffix(Self.message.count - 1))
        }
    }

    /// ここまでに読んだ中に、ポートを取れなかった文があったか。
    var found: Bool { state.withLock { $0.found } }

    /// サーバーが終わった後に呼ぶ。最後の出力まで読んでから答える。
    func detected() async -> Bool {
        _ = await ended.wait(timeout: Tuning.llmServerOutputGrace)
        return found
    }
}
