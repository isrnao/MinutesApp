import Foundation

/// 議事録用と用語の判定用で共通の入力。
package struct Prompt: Sendable, Equatable {
    package var system: String
    package var user: String
    /// 日付の確定をアプリで行う場合は、従来の早見表をモデルに重ねて渡さない。
    package var usesDateReferences = false

    package init(system: String, user: String) {
        self.system = system
        self.user = user
    }
}

/// テンプレートの中の、会議ごとに書き換える所。
package enum TemplateField: String, Sendable, CaseIterable {
    case language = "{言語}"
    case meetingDate = "{会議日}"
    case startTime = "{開始時刻}"

    /// 前の版の書き方。利用者が作ったテンプレートに残っているので、同じように書き換える。
    var former: String {
        switch self {
        case .language: "{LANGUAGE}"
        case .meetingDate: "{MEETING_DATE}"
        case .startTime: "{MEETING_TIME}"
        }
    }
}

package enum PromptBuilder {
    /// 会議日が無いとき（取り込み）に、テンプレートの日付と時刻に入れる値。
    package static let missingValue = "不明"

    package struct MeetingTime: Sendable, Equatable {
        package var date: String
        package var time: String
    }

    /// 会議の日付（`yyyy-MM-dd`）と時刻（`HH:mm`）。en_US_POSIX・グレゴリオ暦で、指定の時間帯で書く。
    package static func meetingTime(for start: Date, timeZone: TimeZone = .autoupdatingCurrent) -> MeetingTime {
        MeetingTime(
            date: DateFormatting.string(from: start, format: "yyyy-MM-dd", timeZone: timeZone),
            time: DateFormatting.string(from: start, format: "HH:mm", timeZone: timeZone)
        )
    }

    /// 依頼文を作る。
    /// - Parameters:
    ///   - template: テンプレート（`templates/ja_v4.md`）の中身。空なら使えないので、呼ぶ側で止める。
    ///   - language: `TemplateField.language` に入れる言葉（`Japanese`）。
    ///   - meetingStart: 会議の開始。nil（取り込み）なら時刻の前置きを付けず、日付と時刻を「不明」にする。
    package static func build(
        template: String,
        language: String,
        meetingStart: Date?,
        transcript: String,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> Prompt {
        let time = meetingStart.map { meetingTime(for: $0, timeZone: timeZone) }
        let instructions = TemplateField.allCases.reduce(template) { text, field in
            let value =
                switch field {
                case .language: language
                case .meetingDate: time?.date ?? missingValue
                case .startTime: time?.time ?? missingValue
                }
            return text.replacingOccurrences(of: field.rawValue, with: value)
                .replacingOccurrences(of: field.former, with: value)
        }
        return Prompt(system: (time.map(header) ?? "") + instructions, user: transcript)
    }

    /// 会議日の見出し。`Date:` の行は `PromptContext` も読む。
    /// 読み方の説明を足すと、架空会議 04 でタスクの落ちが増えた。
    private static func header(_ time: MeetingTime) -> String {
        "Date: \(time.date)\nTime: \(time.time)\n\n"
    }
}

/// 日付の書式（en_US_POSIX・グレゴリオ暦）。
package enum DateFormatting {
    package static func string(from date: Date, format: String, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        // DateFormatter は作るのが重いが、1 件の処理で数回しか呼ばないので、そのつど作る（共有の可変状態を持たない）。
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}
