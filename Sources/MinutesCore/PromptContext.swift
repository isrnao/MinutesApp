import Foundation

/// 話者ラベルがない場合の注意書きと、日付の早見表。
package enum PromptContext {
    private static let note = """


        注意: この文字起こしには話者名が付いていない（話者を区別できなかった）。参加者と担当者は、発言の中に名前が出てくる場合だけ書き、それ以外は「不明」と書く。「話者1」「自分」「相手側」などのラベルを新しく付けない。
        """

    package static func augment(_ prompt: Prompt) -> Prompt {
        var result = prompt
        if !prompt.usesDateReferences, let match = prompt.system.firstMatch(of: /(?m)^Date:\s*(\d{4}-\d{2}-\d{2})\s*$/)
        {
            guard let table = dateTable(String(match.1)) else { return prompt }
            result.system = table + prompt.system
        }
        if lacksSpeakers(prompt.user) { result.system += note }
        return result
    }

    private static func lacksSpeakers(_ text: String) -> Bool {
        let lines = TranscriptLine.all(in: text)
        return lines.count >= 5 && lines.count(where: { $0.label != nil }) * 10 < lines.count
    }

    /// 会議日の暦だけを扱う。月曜起算で、実行環境の時差・夏時間に依存しない。
    static func dateTable(_ day: String) -> String? {
        MeetingCalendar(day)?.table
    }
}

/// 相対表現の解決と旧テンプレートの早見表で同じ日付を使う。会議地の暦日に変換してから作る。
struct MeetingCalendar {
    private(set) var dates: [String: String] = [:]
    private let calendar: Calendar
    private let formatter: DateFormatter
    /// 今月と来月（1〜12）。
    private let months: [Int]

    private static let weekdays = "月火水木金土日".map { "\($0)曜" }
    private static let weeks = ["今週", "来週", "再来週"]

    init?(_ day: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: day), formatter.string(from: date) == day,
            let month = calendar.dateInterval(of: .month, for: date),
            let next = calendar.dateInterval(of: .month, for: month.end),
            let year = calendar.dateInterval(of: .year, for: date)
        else { return nil }
        self.calendar = calendar
        self.formatter = formatter
        months = [month, next].map { calendar.component(.month, from: $0.start) }

        func stamp(_ d: Date, _ days: Int = 0) -> String {
            formatter.string(from: d.addingTimeInterval(Double(days) * 86400))
        }
        let today = weekday(date)
        dates = [
            "今日": day, "明日": stamp(date, 1), "明後日": stamp(date, 2),
            "今月末": stamp(month.end, -1), "来月末": stamp(next.end, -1), "年内": stamp(year.end, -1),
        ]
        for (i, name) in Self.weekdays.enumerated() {
            dates[name] = stamp(date, (i - today + 6) % 7 + 1)
            for (k, week) in Self.weeks.enumerated() { dates[week + name] = stamp(date, 7 * k + i - today) }
        }
        for (k, week) in Self.weeks.enumerated() { dates[week + "中"] = stamp(date, 7 * k + 6 - today) }
        for (label, number, interval) in [("今月", months[0], month), ("来月", months[1], next)] {
            for d in 0..<Int(interval.duration / 86400) {
                let value = stamp(interval.start, d)
                let nth = "第\(d / 7 + 1)" + Self.weekdays[(weekday(interval.start) + d) % 7]
                dates["\(label)\(d + 1)日"] = value
                dates["\(number)月" + nth] = value
                dates[label + nth] = value
            }
        }
    }

    /// 月曜を 0 とする。
    private func weekday(_ date: Date) -> Int { (calendar.component(.weekday, from: date) + 5) % 7 }

    /// 依頼文に付ける早見表。使うのは `Date:` の行がある利用者のテンプレートだけなので、`dates` とは別に作る。
    var table: String {
        func weekdayName(_ key: String) -> String {
            dates[key].flatMap { formatter.date(from: $0) }.map { String(Self.weekdays[weekday($0)].prefix(1)) } ?? ""
        }
        func plain(_ key: String) -> String { "\(key)=\(dates[key] ?? "")" }
        func full(_ key: String) -> String { "\(plain(key))(\(weekdayName(key)))" }
        func row(_ items: [String]) -> String { items.joined(separator: " ") }
        var lines = [
            "日付の早見表（会議日 \(dates["今日"] ?? "") は\(weekdayName("今日"))曜日。週は月曜始まり）:",
            row(["今日", "明日", "明後日"].map(full)),
            "曜日だけ（直近のその曜日）: " + row(Self.weekdays.map(plain)),
        ]
        for week in Self.weeks { lines.append(row(Self.weekdays.map { plain(week + $0) })) }
        lines.append(
            row([full("今週中") + "まで", full("来週中") + "まで", full("今月末"), full("来月末"), plain("年内") + "まで"]))
        for month in months {
            var items: [String] = []
            for name in Self.weekdays.prefix(5) {
                for nth in 1...5 {
                    guard let date = dates["\(month)月第\(nth)\(name)"] else { continue }
                    items.append("\(month)月の第\(nth)\(name)=\(date)")
                }
            }
            lines.append(row(items))
        }
        return lines.joined(separator: "\n") + "\n\n"
    }
}
