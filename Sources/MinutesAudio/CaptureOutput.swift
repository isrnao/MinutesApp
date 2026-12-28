import Foundation
import MinutesCore

/// 受け取り側は ioQueue だけ。書き込みと WAV の同期は別の直列キューで順に行う。
/// stop で受け取りを止めた後に drain してから、呼び出し元が WAV を閉じる。
final class CaptureOutput: @unchecked Sendable {
    private let queue: DispatchQueue
    private let slots: DispatchSemaphore
    private let writer: StreamingWAVWriter
    private var writeFailed = false  // 書き込みキューだけで変更

    private var gapFiller = TimelineGapFiller(sampleRate: ModelAudio.sampleRate)
    private var pendingSilence = 0
    private var overflowed = false
    private var silentFrames = 0
    private var maxSilentFrames = 0
    /// 無音でない音を一度でも受け取ったか。
    private(set) var hasSound = false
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
            overflowed = true
            return
        }
        let pad = pendingSilence
        pendingSilence = 0
        queue.async { [self] in
            defer { slots.signal() }
            do {
                try writer.appendSilence(frames: pad)
                try samples.withUnsafeBufferPointer { try writer.append($0) }
            } catch {
                writeFailed = true
            }
        }
    }

    /// 最後のバッファーがあふれた場合も末尾の無音を書き切る。
    func drain() -> Bool {
        queue.sync {
            do { try writer.appendSilence(frames: pendingSilence) } catch { writeFailed = true }
            pendingSilence = 0
            return !writeFailed && !overflowed
        }
    }
}

/// controlQueue 上だけで使う。別の再構築や停止が先に入ったら古い再試行を無効にする。
final class CaptureRetry: @unchecked Sendable {
    private var generation = 0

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
            do { try build() } catch {
                guard let delay = remaining.first else {
                    failed()
                    return
                }
                queue.asyncAfter(deadline: .now() + delay) { attempt(remaining.dropFirst()) }
            }
        }
        attempt(delays)
    }
}
