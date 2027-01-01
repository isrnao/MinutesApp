import Foundation
import MinutesCore
import os

/// 1 件の録音の時計。相手側とマイクで同じものを使い、録音を始めた所を 0 とする時間軸に、2 本の音を並べる。
///
/// 起きている間と短いスリープの間は進む。`Tuning.longestFilledSleep` を超えるスリープは、あいだを無音で埋めると
/// 録音が何時間分にもなるので、進めずに飛ばす。飛ばすかどうかを音声ごとに決めると 2 本がずれるため、ここで 1 回だけ決める。
package final class RecordingClock: Sendable {
    /// 同じ瞬間の 2 つの時計（秒）。差の増えた分が、スリープしていた長さ。
    struct Reading: Sendable {
        /// スリープ中も進む時計。
        var elapsed: Double
        /// 起きている間だけ進む時計。
        var awake: Double

        static func current() -> Reading {
            Reading(elapsed: seconds(mach_continuous_time()), awake: seconds(mach_absolute_time()))
        }

        private static let secondsPerTick: Double = {
            var info = mach_timebase_info_data_t()
            mach_timebase_info(&info)
            return Double(info.numer) / Double(info.denom) / 1e9
        }()

        private static func seconds(_ ticks: UInt64) -> Double { Double(ticks) * secondsPerTick }
    }

    private struct State {
        /// この時計の 0 に当たる、スリープ中も進む時計の値。長いスリープの分だけ後ろへずらす。
        var origin: Double
        var slept: Double
    }

    private let read: @Sendable () -> Reading
    private let state: OSAllocatedUnfairLock<State>

    package convenience init() { self.init(read: Reading.current) }

    init(read: @escaping @Sendable () -> Reading) {
        self.read = read
        let start = read()
        state = OSAllocatedUnfairLock(
            initialState: State(origin: start.elapsed, slept: start.elapsed - start.awake))
    }

    /// 録音の時間軸での今の時刻（秒）。
    package func now() -> Double {
        // 2 本の音は別のスレッドから読む。スリープをまたいで古い値と新しい値が入れ替わらないよう、ロックの中で読む。
        state.withLock { state in
            let reading = read()
            let slept = reading.elapsed - reading.awake
            if slept - state.slept > Tuning.longestFilledSleep { state.origin += slept - state.slept }
            state.slept = slept
            return reading.elapsed - state.origin
        }
    }
}
