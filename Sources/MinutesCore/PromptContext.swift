import Foundation

/// 話者ラベルがない場合の注意書きと、日付の早見表。
package enum PromptContext {
    private static let note = """


        注意: この文字起こしには話者名が付いていない（話者を区別できなかった）。参加者と担当者は、発言の中に名前が出てくる場合だけ書き、それ以外は「不明」と書く。SPEAKER_0・Me・Remote などのラベルを自分で付けない。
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
        var lines = 0
        var labeled = 0
        for line in text.split(whereSeparator: \.isNewline) {
            guard let match = line.prefixMatch(of: /^\[(?:\d+:)?\d{1,2}:\d{2}\]\s*(.*)$/) else { continue }
            lines += 1
            if match.1.prefixMatch(of: /^[^:：\s][^:：\n]{0,40}?:\s/) != nil { labeled += 1 }
        }
        return lines >= 5 && labeled * 10 < lines
    }

    /// 会議日の暦だけを扱う。月曜起算で、実行環境の時差・夏時間に依存しない。
    static func dateTable(_ day: String) -> String? {
        MeetingCalendar(day)?.table
    }
}

/// 相対表現の解決と旧テンプレートの早見表で同じ日付を使う。会議地の暦日に変換してから作る。
struct MeetingCalendar {
    let table: String
    let dates: [String: String]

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
        let weekdays = Array("月火水木金土日")
        func offset(_ d: Date, _ days: Int) -> Date { d.addingTimeInterval(Double(days) * 86400) }
        func weekday(_ d: Date) -> Int { (calendar.component(.weekday, from: d) + 5) % 7 }
        func stamp(_ d: Date) -> String { formatter.string(from: d) }
        func full(_ d: Date) -> String { "\(stamp(d))(\(weekdays[weekday(d)]))" }
        let monday = offset(date, -weekday(date))
        var dates = [
            "今日": day, "明日": stamp(offset(date, 1)), "明後日": stamp(offset(date, 2)),
            "今月末": stamp(offset(month.end, -1)), "来月末": stamp(offset(next.end, -1)),
            "年内": stamp(offset(year.end, -1)),
        ]
        var lines = [
            "日付の早見表（会議日 \(day) は\(weekdays[weekday(date)])曜日。週は月曜始まり）:",
            "今日=\(full(date)) 明日=\(full(offset(date, 1))) 明後日=\(full(offset(date, 2)))",
        ]
        let upcoming = (0..<7).map { i in
            let delta = (i - weekday(date) + 6) % 7 + 1
            let key = "\(weekdays[i])曜"
            let value = stamp(offset(date, delta))
            dates[key] = value
            return "\(key)=\(value)"
        }
        lines.append("曜日だけ（直近のその曜日）: " + upcoming.joined(separator: " "))
        for (k, label) in ["今週", "来週", "再来週"].enumerated() {
            dates[label + "中"] = stamp(offset(monday, 7 * k + 6))
            lines.append(
                (0..<7).map { i in
                    let key = "\(label)\(weekdays[i])曜"
                    let value = stamp(offset(monday, 7 * k + i))
                    dates[key] = value
                    return "\(key)=\(value)"
                }.joined(separator: " "))
        }
        lines.append(
            "今週中=\(full(offset(monday, 6)))まで 来週中=\(full(offset(monday, 13)))まで "
                + "今月末=\(full(offset(month.end, -1))) 来月末=\(full(offset(next.end, -1))) 年内=\(stamp(offset(year.end, -1)))まで"
        )
        for interval in [month, next] {
            let number = calendar.component(.month, from: interval.start)
            let label = interval == month ? "今月" : "来月"
            var current = interval.start
            while current < interval.end {
                dates["\(label)\(calendar.component(.day, from: current))日"] = stamp(current)
                current = offset(current, 1)
            }
            var items: [String] = []
            for i in 0..<7 {
                var d = offset(interval.start, (i - weekday(interval.start) + 7) % 7)
                var nth = 1
                while d < interval.end {
                    let key = "第\(nth)\(weekdays[i])曜"
                    dates["\(number)月" + key] = stamp(d)
                    dates[label + key] = stamp(d)
                    if i < 5 { items.append("\(number)月の第\(nth)\(weekdays[i])曜=\(stamp(d))") }
                    d = offset(d, 7)
                    nth += 1
                }
            }
            lines.append(items.joined(separator: " "))
        }
        self.dates = dates
        table = lines.joined(separator: "\n") + "\n\n"
    }
}
