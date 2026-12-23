import Dispatch
import MinutesCore
import os

/// 子プロセスの終了の知らせ。`Process.terminationHandler` から受け、待つ側には上限の時間を付ける。
///
/// `Process.waitUntilExit()` は使わない。呼んだスレッドで実行ループを上限なしで回して知らせを待つため、並行処理のスレッドで
/// 呼ぶと、子が終わっていても戻らないことがあった（1 つずつ流して 7〜12 回目に止まった）。
final class ProcessExit: Sendable {
    private struct State {
        var exited = false
        var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
        var nextID = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    /// 終わったか。
    var hasExited: Bool { state.withLock { $0.exited } }

    /// `terminationHandler` から呼ぶ。待っている全員を起こす。
    func markExited() {
        let waiters = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
            state.exited = true
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: true) }
    }

    /// 終わるのを待つ。終わったら true、`timeout` を過ぎたら false。
    /// 呼んだ Task が取り消されていても、終わるか時間が過ぎるまで待つ（子が残ったまま次の推論を始めないため）。
    func wait(timeout: Duration) async -> Bool {
        await withCheckedContinuation { continuation in
            let id = state.withLock { state -> Int? in
                guard !state.exited else { return nil }
                state.nextID += 1
                state.waiters[state.nextID] = continuation
                return state.nextID
            }
            guard let id else {
                continuation.resume(returning: true)
                return
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout.dispatchInterval) {
                let waiter = self.state.withLock { $0.waiters.removeValue(forKey: id) }
                waiter?.resume(returning: false)
            }
        }
    }
}
