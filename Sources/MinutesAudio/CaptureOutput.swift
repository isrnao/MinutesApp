import Foundation
import MinutesCore
import os

/// 受け取り側は ioQueue だけ。書き込みと WAV の同期は別の直列キューで順に行う。
/// stop で受け取りを止めた後に drain してから、呼び出し元が WAV を閉じる。
final class CaptureOutput: @unchecked Sendable {
    private let queue: DispatchQueue
    private let slots: DispatchSemaphore
    private let writer: StreamingWAVWriter
    /// 書けなかった音の長さ。次に書けたときに、同じ長さの無音を先に足す。書き込みキューだけで使う。
    private var unsavedFrames = 0
    /// 書き込みの様子。書き込みキューで変え、ほかのスレッドからも読む。
    private struct Saving {
        /// 最後の書き込みに失敗したままか。
        var isFailing = false
        /// 一度でも失敗したか。
        var hasFailed = false
    }
    private let saving = OSAllocatedUnfairLock(initialState: Saving())

    private var gapFiller = TimelineGapFiller(sampleRate: ModelAudio.sampleRate)
    private var pendingSilence = 0
    /// 変換に失敗した末尾。次の成功か drain で、穴埋めと同じ規則で無音にする。
    private var pendingDropEnd: Double?
    /// あふれたか変換に失敗して、無音に替えた所がある。
    private var lostAudio = false
    private var silentFrames = 0
    private var maxSilentFrames = 0
    /// 無音でない音を一度でも受け取ったか。
    private(set) var hasSound = false
    /// いま、ディスクに書けていないか。
    var isFailingToSave: Bool { saving.withLock { $0.isFailing } }
    var firstBufferTime: Double? { gapFiller.startTime }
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
        pendingDropEnd = nil
        if samples.allSatisfy({ $0 == 0 }) {
            silentFrames += samples.count
            maxSilentFrames = max(maxSilentFrames, silentFrames)
        } else {
            silentFrames = 0
            hasSound = true
        }
        pendingSilence += gapFiller.framesToPad(beforeBufferAt: time, frames: samples.count)
        // ストレージの停止時も受け取りは待たせず、失った分を無音にして時刻を保つ。
        guard slots.wait(timeout: .now()) == .success else {
            pendingSilence += samples.count
            lostAudio = true
            return
        }
        let pad = pendingSilence
        pendingSilence = 0
        queue.async { [self] in
            defer { slots.signal() }
            save(samples, after: pad)
        }
    }

    /// 無音と音を書く（書き込みキューの上）。空き容量が戻るなどしてまた書けるようになったら、音は元の時刻の続きに入る。
    private func save(_ samples: [Float], after silence: Int) {
        unsavedFrames += silence
        do {
            try writer.appendSilence(frames: unsavedFrames)
            unsavedFrames = 0
            try samples.withUnsafeBufferPointer { try writer.append($0) }
            saving.withLock { $0.isFailing = false }
        } catch {
            unsavedFrames += samples.count
            saving.withLock { $0 = Saving(isFailing: true, hasFailed: true) }
        }
    }

    /// 変換に失敗したバッファー。正常な出力待ちとは分け、落ちた分は穴埋めに任せる。
    func receiveDropped(frames: Int, at time: Double) {
        guard frames > 0 else { return }
        gapFiller.noteStartIfNeeded(time)
        lostAudio = true
        pendingDropEnd = time + Double(frames) / Double(ModelAudio.sampleRate)
    }

    /// 最後のバッファーがあふれた場合も末尾の無音を書き切る。変換失敗の末尾もここで埋める。
    func drain() -> Bool {
        if let end = pendingDropEnd {
            pendingSilence += gapFiller.framesToPad(beforeBufferAt: end, frames: 0)
            pendingDropEnd = nil
        }
        return queue.sync {
            save([], after: pendingSilence)
            pendingSilence = 0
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
