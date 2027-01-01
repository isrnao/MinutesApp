/// マイクのずれ（マイク − 相手側、秒）。今の録音は 2 本の頭がそろっているので 0。前の版の録音と、コマンド版で渡した値に使う。
package enum MicDelay {
    /// 1 日を超えるずれは、壊れた記録とみなす。
    private static let limit = 86_400.0

    /// ファイルや引数から読んだ値を確かめる。使えない値なら 0（ずれなし）。
    package static func orZero(_ delay: Double) -> Double {
        abs(delay) <= limit ? delay : 0
    }
}
