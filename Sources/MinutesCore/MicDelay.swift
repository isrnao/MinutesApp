/// マイクのずれ（マイク − 相手側、秒）。
public enum MicDelay {
    /// これより大きいずれは、機器の切り替えで最初の時刻がずれたものとみなして切り詰める。
    public static let maxMagnitude = 30.0

    public static func clamped(_ delay: Double) -> Double {
        min(max(delay, -maxMagnitude), maxMagnitude)
    }
}
