import Foundation

/// 議事録用と用語の判定用で共通の入力。
public struct Prompt: Sendable, Equatable {
    public var system: String
    public var user: String
    /// 日付の確定をアプリで行う場合は、従来の早見表をモデルに重ねて渡さない。
    package var usesDateReferences = false

    public init(system: String, user: String) {
        self.system = system
        self.user = user
    }
}

public enum PromptBuilder {
    /// 会議日が無いとき（取り込み）に、テンプレートの日付と時刻に入れる値。
    public static let unknownMetadata = "Unknown"

    public struct MeetingTime: Sendable, Equatable {
        public var date: String
        public var time: String
    }

    /// 会議の日付（`yyyy-MM-dd`）と時刻（`HH:mm`）。en_US_POSIX・グレゴリオ暦で、指定の時間帯で書く。
    public static func meetingTime(for start: Date, timeZone: TimeZone = .autoupdatingCurrent) -> MeetingTime {
        MeetingTime(
            date: DateFormatting.string(from: start, format: "yyyy-MM-dd", timeZone: timeZone),
            time: DateFormatting.string(from: start, format: "HH:mm", timeZone: timeZone)
        )
    }

    /// 依頼文を作る。
    /// - Parameters:
    ///   - template: テンプレート（`templates/ja_v4.md`）の中身。空なら使えないので、呼ぶ側で止める。
    ///   - language: `{LANGUAGE}` に入れる言葉（`Japanese`）。
    ///   - meetingStart: 会議の開始。nil（取り込み）なら時刻の前置きを付けず、日付と時刻を `Unknown` にする。
    public static func build(
        template: String,
        language: String,
        meetingStart: Date?,
        transcript: String,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> Prompt {
        let time = meetingStart.map { meetingTime(for: $0, timeZone: timeZone) }
        let values = [
            "{LANGUAGE}": language, "{MEETING_DATE}": time?.date ?? unknownMetadata,
            "{MEETING_TIME}": time?.time ?? unknownMetadata,
        ]
        let instructions = values.reduce(template) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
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
