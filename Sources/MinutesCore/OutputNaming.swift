import Foundation

/// 出力のファイル名を決める。
public enum OutputNaming {
    /// `<yyyyMMdd_HHmm>_<会議名>_<ID の先頭>`。
    /// - Parameter start: 会議の開始。無ければ、呼ぶ側でジョブを受け付けた時刻を渡す。
    public static func basename(title: String, start: Date, id: UUID, timeZone: TimeZone = .autoupdatingCurrent)
        -> String
    {
        let date = DateFormatting.string(from: start, format: "yyyyMMdd_HHmm", timeZone: timeZone)
        return "\(date)_\(slug(title))_\(shortID(id))"
    }

    /// 生成モデルが付けた会議名での名前。長い文を付けたときも、ファイル名の上限（255 バイト）を超えないよう切る。
    package static func basename(generatedTitle title: String, start: Date, id: UUID, timeZone: TimeZone) -> String {
        basename(title: String(title.prefix(Tuning.fileTitleLength)), start: start, id: id, timeZone: timeZone)
    }

    /// ID の先頭 8 文字の小文字。
    public static func shortID(_ id: UUID) -> String { id.uuidString.prefix(8).lowercased() }

    /// 会議名をファイル名に使える形にする。文字（日本語を含む）・数字・`-`・`_` だけを小文字で残し、空白は `_` にする。
    /// 何も残らなければ `meeting`。録音のファイル名から取り込んだときに日付が重ならないよう、先頭の日付は除く。
    public static func slug(_ title: String) -> String {
        let undated = title.replacing(/^(?:\d{8}_(?:\d{6}|\d{4})_)+/, with: "")
        var slug = String.UnicodeScalarView()
        for scalar in (undated.isEmpty ? title : undated).lowercased().unicodeScalars {
            if scalar == " " {
                slug.append("_")
            } else if scalar == "-" || scalar == "_" || CharacterSet.alphanumerics.contains(scalar) {
                slug.append(scalar)
            }
        }
        return slug.isEmpty ? "meeting" : String(slug)
    }
}
