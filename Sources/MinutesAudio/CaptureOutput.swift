import Foundation
import MinutesCore
import os

/// 受け取り側は ioQueue だけ。書き込みと WAV の同期は別の直列キューで順に行う。
/// stop で受け取りを止めた後に drain してから、呼び出し元が WAV を閉じる。
///
/// 音には、受け取ったときに録音の中での位置を付ける。書くときは、書き終えた所からその位置までを無音で埋める。
/// 空白・あふれ・変換の失敗・書き込みの失敗のどれで欠けても、後の音は正しい時刻に入る。
final class CaptureOutput: @unchecked Sendable {
    private let queue: DispatchQueue
    private let slots: DispatchSemaphore
    private let writer: StreamingWAVWriter
    /// 書き込みの様子。書き込みキューで変え、ほかのスレッドからも読む。
    private struct Saving {
        /// 最後の書き込みに失敗したままか。
        var isFailing = false
        /// 一度でも失敗したか。
        var hasFailed = false
    }
    private let saving = OSAllocatedUnfairLock(initialState: Saving())

    private var timeline = TrackTimeline(sampleRate: ModelAudio.sampleRate)
    /// あふれたか変換に失敗して、無音に替えた所がある。
    private var lostAudio = false
    private var silentFrames = 0
    private var maxSilentFrames = 0
    /// 無音でない音を一度でも受け取ったか。
    private(set) var hasSound = false
    /// いま、ディスクに書けていないか。
    var isFailingToSave: Bool { saving.withLock { $0.isFailing } }
    var longestSilenceSeconds: Double { Double(maxSilentFrames) / Double(ModelAudio.sampleRate) }

    init(
        writer: StreamingWAVWriter, capacity: Int = 256,
        queue: DispatchQueue = DispatchQueue(label: "local.llm-minutes.app.wav", qos: .userInitiated)
    ) {
        self.writer = writer
        self.queue = queue
        slots = DispatchSemaphore(value: capacity)
    }

    func receive(_ samples: [Float], at time: Double) {
        guard !samples.isEmpty else { return }
        if samples.allSatisfy({ $0 == 0 }) {
            silentFrames += samples.count
            maxSilentFrames = max(maxSilentFrames, silentFrames)
        } else {
            silentFrames = 0
            hasSound = true
        }
        let position = timeline.place(samples.count, at: time)
        // ストレージの停止時も受け取りは待たせない。失った分は、次に書く音の前の無音になる。
        guard slots.wait(timeout: .now()) == .success else {
            lostAudio = true
            return
        }
        queue.async { [self] in
            defer { slots.signal() }
            save(samples, at: position)
        }
    }

    /// 書き終えた所から `position` までの無音と、音を書く（書き込みキューの上）。
    private func save(_ samples: [Float], at position: Int) {
        do {
            try writer.appendSilence(frames: position - writer.frameCount)
            try samples.withUnsafeBufferPointer { try writer.append($0) }
            saving.withLock { $0.isFailing = false }
        } catch {
            saving.withLock { $0 = Saving(isFailing: true, hasFailed: true) }
        }
    }

    /// 変換に失敗したバッファー。正常な出力待ちとは分け、同じ長さの場所だけを取る。
    func receiveDropped(frames: Int, at time: Double) {
        guard frames > 0 else { return }
        lostAudio = true
        _ = timeline.place(frames, at: time)
    }

    /// 書き残しを待ち、末尾で失った分も無音で書き切る。欠けた音があれば false。
    func drain() -> Bool {
        queue.sync {
            save([], at: timeline.end)
            return !saving.withLock { $0.hasFailed } && !lostAudio
        }
    }
}

/// controlQueue 上だけで使う。別の再構築や停止が先に入ったら古い再試行を無効にする。
/// 打ち切りの記録だけは、ほかのスレッドからも読める。
final class CaptureRetry: @unchecked Sendable {
    private struct Outcome {
        var gaveUp = false
        var interrupted = false
    }

    private var generation = 0
    private let outcome = OSAllocatedUnfairLock(initialState: Outcome())

    /// 打ち切ったまま、作り直せていないか。
    var gaveUp: Bool { outcome.withLock { $0.gaveUp } }
    /// 一度でも打ち切ったか。そのあと作り直せても、間の音は欠けている。
    var interrupted: Bool { outcome.withLock { $0.interrupted } }

    func cancel() { generation += 1 }

    func start(
        on queue: DispatchQueue, delays: ArraySlice<Double> = [0.3, 0.6, 1.2, 2, 2],
        build: @escaping @Sendable () throws -> Void, failed: @escaping @Sendable () -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(queue))
        cancel()
        let current = generation
        @Sendable func attempt(_ remaining: ArraySlice<Double>) {
            guard generation == current else { return }
            do {
                try build()
                guard generation == current else { return }
                outcome.withLock { $0.gaveUp = false }
            } catch {
                guard generation == current else { return }
                guard let delay = remaining.first else {
                    outcome.withLock { $0 = Outcome(gaveUp: true, interrupted: true) }
                    failed()
                    return
                }
                queue.asyncAfter(deadline: .now() + delay) { attempt(remaining.dropFirst()) }
            }
        }
        attempt(delays)
    }
}
