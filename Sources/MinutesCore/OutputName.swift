import Foundation

/// 保存したファイルに共通する名前（`yyyyMMdd_HHmm_会議名_8桁のID`）を読み取ったもの。`OutputNaming.basename` の逆。
/// 会議名にはアンダースコアが入りうるので、日時は左端、ID は右端から決まった長さだけを読む。
package struct OutputName: Sendable, Hashable {
    /// 名前の全体。会議をまとめるときは、必ずこれを使う（会議名や ID だけでは、別の会議と重なりうる）。
    package let text: String
    package let start: Date
    /// ファイル名に使った会議名。
    package let title: String
    /// 録音の ID の先頭 8 文字。
    package let shortID: String

    /// 今の形に正確に一致しなければ nil。
    package init?(_ text: String, timeZone: TimeZone = .autoupdatingCurrent) {
        let bytes = Array(text.utf8)
        let underscore = UInt8(ascii: "_")
        // 日時 13 文字、区切り 2 つ、ID 8 文字に、1 文字以上の会議名。
        guard bytes.count > 23, bytes[8] == underscore, bytes[13] == underscore, bytes[bytes.count - 9] == underscore,
            let date = Self.number(bytes[0..<8]), let time = Self.number(bytes[9..<13]),
            bytes.suffix(8).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
            let title = String(bytes: bytes[14..<(bytes.count - 9)], encoding: .utf8), !title.contains("/")
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = DateComponents(year: date / 10_000, month: date / 100 % 100, day: date % 100)
        guard time / 100 < 24, time % 100 < 60, day.isValidDate(in: calendar) else { return nil }
        var minute = day
        (minute.hour, minute.minute) = (time / 100, time % 100)
        guard let start = calendar.date(from: minute) else { return nil }
        self.text = text
        self.start = start
        self.title = title
        shortID = String(decoding: bytes.suffix(8), as: UTF8.self)
    }

    private static func number(_ digits: ArraySlice<UInt8>) -> Int? {
        var value = 0
        for digit in digits {
            guard (48...57).contains(digit) else { return nil }
            value = value * 10 + Int(digit - 48)
        }
        return value
    }
}
