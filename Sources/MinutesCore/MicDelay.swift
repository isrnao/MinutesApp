/// マイクのずれ（マイク − 相手側、秒）。
package enum MicDelay {
    /// これより大きいずれは、機器の切り替えで最初の時刻がずれたものとみなして切り詰める。
    package static let maxMagnitude = 30.0

    package static func clamped(_ delay: Double) -> Double {
        min(max(delay, -maxMagnitude), maxMagnitude)
    }
}
