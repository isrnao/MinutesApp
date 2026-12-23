import Foundation

/// 1 会議限りの参照。表記ゆれと繰り返しには同じ番号を割り当てる。
package struct RelativeDateResolver: Sendable {
    struct Reference: Sendable {
        let id: String
        let phrase: String
        let date: String
    }

    let references: [String: Reference]
    let source: String
    let explicitDates: Set<String>
    let withdrawn: Set<String>
    let day: String?
    let prefix: String
    package let annotated: String

    // 長い表現を優先する。「先週の水曜」「第2水曜」「12月末」等の一部を切り出さない。
    static let phrase = [
        #"(?<![年\d])(?:今月|来月|[1１][0-2０-２]月|[0０]?[1-9１-９]月)の?第[1-5１-５一二三四五][月火水木金土日]曜日?"#,
        #"(?:今月|来月)の?[0-3０-３]?[0-9０-９]日(?!間|後|前|目)"#,
        #"(?<![再翌])(?:再来週|来週|今週)(?:の?[月火水木金土日]曜日?|中(?![盤旬頃ごば]))"#,
        #"(?<![週の第毎日月火水木金土回年\d一二三四五最終翌先])[月火水木金土日]曜日?"#,
        #"今月末|来月末|(?<![\d一二三四五六七八九十今来先毎翌年])月末|(?<![\d年])年内(?!\d)"#,
        #"(?:明後日|あさって|明日(?!香)|あした|今日(?!子)|本日)中?"#,
    ].joined(separator: "|")

    static func key(_ phrase: String) -> String {
        var text = phrase.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "の", with: "")
            .replacingOccurrences(of: "曜日", with: "曜")
            .replacingOccurrences(of: "あさって", with: "明後日")
            .replacingOccurrences(of: "あした", with: "明日")
            .replacingOccurrences(of: "本日", with: "今日")
        if text.hasSuffix("日中") { text.removeLast() }
        if text == "月末" { return "今月末" }
        if text.hasPrefix("0") { text.removeFirst() }
        text = text.replacingOccurrences(of: "月0", with: "月")
        if text.contains("第") {
            for (i, numeral) in "一二三四五".enumerated() {
                text = text.replacingOccurrences(of: String(numeral), with: String(i + 1))
            }
        }
        return text
    }

    // 日付全体の一致を見る。例えば「11月2日」を「1月2日」の根拠には使わない。
    static let absolute =
        #"(?:[0-9]{4}[-/年][0-9]{1,2}[-/月][0-9]{1,2}日?|[0-9]{1,2}月[0-9]{1,2}日(?!間|後|前|目)|[0-9]{1,2}/[0-9]{1,2})"#

    static func absoluteKey(_ value: String) -> String {
        value.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }.map(String.init).joined(separator: "-")
    }

    /// 日付の扱いがテンプレートに書かれていない場合も、番号と発言を一緒に返すようにする。
    package func prepare(_ prompt: Prompt) -> Prompt {
        var result = prompt
        result.usesDateReferences = day != nil
        result.user = annotated
        if annotated != source && !prompt.system.contains("【D番号】") {
            result.system = "日付の計算は保存時に行います。期限は相対表現と直後の【D番号】をそのまま転記し、日付に変換しないでください。\n" + result.system
        }
        return result
    }

    package init(transcript: String, day: String?) {
        source = transcript
        let absolute = try? NSRegularExpression(pattern: #"(?<![\d/])"# + Self.absolute + #"(?![\d/])"#)
        let matches = absolute?.matches(in: transcript, range: NSRange(transcript.startIndex..., in: transcript)) ?? []
        explicitDates = Set(
            matches.compactMap { match in
                guard let range = Range(match.range, in: transcript) else { return nil }
                return Self.absoluteKey(String(transcript[range]))
            })
        self.day = day
        var marker = "【D"
        while transcript.contains(marker) { marker += "D" }
        prefix = marker
        var found: [String: Reference] = [:]
        var removed = Set<String>()
        var result = ""
        if let day, let dates = MeetingCalendar(day)?.dates, let regex = try? NSRegularExpression(pattern: Self.phrase)
        {
            var start = transcript.startIndex
            for item in regex.matches(in: transcript, range: NSRange(transcript.startIndex..., in: transcript)) {
                guard let range = Range(item.range, in: transcript) else { continue }
                let phrase = String(transcript[range])
                let key = Self.key(phrase)
                // 話者ラベルは日付解析の対象外。
                if transcript[range.upperBound...].prefixMatch(of: /^[^:\n：]{0,40}[:：][ ]/) != nil,
                    transcript[..<range.lowerBound].suffix(52).contains(/\[\d{1,2}:\d{2}(?::\d{2})?\] [^:\n：]{0,40}$/)
                {
                    continue
                }
                guard let date = dates[key] else { continue }
                let rest = transcript[range.upperBound...]
                if key == "今日" && rest.hasPrefix("は") { continue }
                // 明示的に撤回された候補は、別の発言に同じ表現があっても自動確定しない。
                if rest.prefix(28).prefixMatch(of: /^(?:まで)?(?:ではなく|じゃなく|でなく|は(?:中止|撤回|取り消し)|[、,]\s*(?:訂正|いや、))/) != nil
                {
                    removed.insert(key)
                    continue
                }
                // 「来週金曜（12月11日）」のような具体日との併記は勝手に上書きしない。
                if rest.prefix(24).prefixMatch(of: /^[（(]?(?:\d{4}[-年])?\d{1,2}[-月\/]\d{1,2}/) != nil { continue }
                let ref =
                    found[key]
                    ?? Reference(
                        id: marker + String(format: "%02d", found.count + 1) + "】", phrase: phrase, date: date)
                found[key] = ref
                result += transcript[start..<range.upperBound] + ref.id
                start = range.upperBound
            }
            result += transcript[start...]
        } else {
            result = transcript
        }
        annotated = result
        references = found
        withdrawn = removed
    }
}
