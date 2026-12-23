import Foundation

/// 重いモデルは同時に動かさない。マイクの補正や用語検索は対応する工程の排他区間内で行う。
package enum HeavyResource: String, Sendable {
    case transcriptionModel
    case diarizationModel
    case minutesGeneration
}

/// 重い資源を、来た順に 1 つずつ使わせる。
package actor HeavyWorkGate {
    /// 順番を持っている人がいるか。待っている人へ渡すときは true のまま渡す。
    private var busy = false
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var waiters: [Waiter] = []
    var waitingCount: Int { waiters.count }
    /// 今使われている資源（表示と試験のため）。
    package private(set) var current: HeavyResource?

    private let lockURL: URL?

    package init(lockURL: URL? = nil) { self.lockURL = lockURL }

    /// 同じユーザーのアプリと CLI が別々の出力先で動いていても、重いモデルは一つずつ使う。
    private func acquireLease() async throws -> FileLease? {
        guard let lockURL else { return nil }
        while true {
            try Task.checkCancellation()
            if let lease = try FileLease.acquireModelLock(at: lockURL) { return lease }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// 順番が来るまで待ち、`body` を実行して、順番を返す。失敗しても順番は必ず返す。
    package func withPermit<T: Sendable>(
        _ resource: HeavyResource,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        if busy {
            let id = UUID()
            let granted = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
            guard granted else { throw CancellationError() }
        } else {
            busy = true
        }
        defer { release() }
        let lease = try await acquireLease()
        defer { withExtendedLifetime(lease) {} }
        current = resource
        try Task.checkCancellation()
        return try await body()
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    private func release() {
        current = nil
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }
}
