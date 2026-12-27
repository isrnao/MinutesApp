import Foundation

extension RelativeDateResolver {
    /// 注釈の曜日、期間、末尾の「まで」も含めて一度だけ置き換える。
    private static let weekday = #"(?:[（(][月火水木金土日](?:曜日?)?[）)]|[ 　]+[月火水木金土日]曜日?)?"#

    /// 議事録本文だけを処理する。書き出し時に添付する文字起こしには触れない。
    package func validate(_ markdown: String) -> String {
        let prefixPattern = NSRegularExpression.escapedPattern(for: prefix)
        let tag = prefixPattern + #"(?:[0-9０-９]+|番号)】"#
        let date = Self.absolute + Self.weekday
        let annotation = #"[（(]"# + date + #"(?:(?:から|〜|～)"# + date + #")?(?:まで)?[）)]"#
        let pattern = [
            "(?<phrase>" + Self.phrase + ")(?<until>まで)?(?:[ 　]*(?<tag>" + tag + "))?(?:[ 　]*(?<note>" + annotation
                + "))?",
            "(?<alone>" + tag + ")",
            #"(?<![\d/])(?<literal>"# + Self.absolute + #")(?![\d/])(?:[ 　]*(?<literalTag>"# + tag + "))?",
        ].joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return markdown }
        var fenced = false
        let lines = markdown.components(separatedBy: "\n").map { line -> String in
            if line.hasPrefix("~~~") || line.hasPrefix("```") {
                fenced.toggle()
                return line
            }
            if fenced { return line }
            let matches = regex.matches(in: line, range: NSRange(line.startIndex..., in: line))
            var result = ""
            var start = line.startIndex
            for item in matches {
                guard let range = Range(item.range, in: line) else { continue }
                func value(_ name: String) -> String {
                    guard let r = Range(item.range(withName: name), in: line) else { return "" }
                    return String(line[r])
                }
                result += line[start..<range.lowerBound]
                start = range.upperBound
                let rest = line[start...]
                let original = String(line[range])
                if !value("literal").isEmpty {
                    result += validateLiteral(
                        value("literal"), marker: value("literalTag"), in: line, before: line[..<range.lowerBound])
                } else if !value("alone").isEmpty {
                    // 単独の番号だけで別のタスクの期限を決めない。
                    if withdrawn.isEmpty, references.count == 1, let ref = references.values.first, ref.id == original {
                        result += rendered(ref.phrase, ref, until: "", rest: rest)
                    } else {
                        result += "要確認"
                    }
                } else {
                    let phrase = value("phrase")
                    let key = Self.key(phrase)
                    let marker = value("tag")
                    let suffix = value("note")
                    let until = value("until")
                    let use =
                        Self.isBareWeekday(key)
                        ? Self.weekdayUse(before: line[..<range.lowerBound], after: Substring(until + rest)) : nil
                    if withdrawn.contains(key) {
                        result += phrase + until + "（要確認）"
                    } else if !suffix.isEmpty && source.contains(original) {
                        result += original
                    } else if key == "今日" && marker.isEmpty && suffix.isEmpty && rest.hasPrefix("は") {
                        result += phrase
                    } else if use == .recurring && (references[key] == nil || undated.contains(key)) {
                        // 習慣の曜日にモデルが添えた番号や日付は、確認を求めずに外す。
                        result += phrase + until
                    } else if let use, use != .deadline, marker.isEmpty, undated.contains(key) {
                        // 発言に期限と習慣の両方がある曜日は、期限の文脈か番号がなければ結び付けない。
                        result += phrase + until + (suffix.isEmpty || day == nil ? "" : "（要確認）")
                    } else if let ref = references[key], accepts(marker, for: ref) {
                        result += rendered(phrase, ref, until: until, rest: rest)
                    } else {
                        result += phrase + until
                        if !marker.isEmpty || (!suffix.isEmpty && day != nil) { result += "（要確認）" }
                    }
                }
            }
            result += line[start...]
            return result
        }
        return Self.checkRepeatedTasks(lines).joined(separator: "\n")
    }

    private func accepts(_ marker: String, for ref: Reference) -> Bool {
        if marker.isEmpty || marker == ref.id { return true }
        // 「金曜」「今週金曜」など、発言に両方あり、暦日も同じ場合のみ許容する。
        return references.contains { key, other in
            !withdrawn.contains(key) && other.id == marker && other.date == ref.date
        }
    }

    private func rendered(_ phrase: String, _ ref: Reference, until: String, rest: Substring) -> String {
        let end = (phrase.hasSuffix("週中") || phrase == "年内") && until.isEmpty && !rest.hasPrefix("まで")
        return phrase + "（" + ref.date + (end ? "まで）" : "）") + until
    }

    private func validateLiteral(_ literal: String, marker: String, in line: String, before: Substring) -> String {
        if before.contains(/^\s*(?:\*\*)?日付\s*[:：](?:\*\*)?\s*$/) { return day ?? "不明" }
        let key = Self.absoluteKey(literal)
        if !marker.isEmpty {
            // 「来月の2日」と「1月2日」の両方が発言にある場合。年を明記していれば年も照合する。
            guard explicitDates.contains(key) else { return "要確認" }
            let agrees = references.contains { phrase, ref in
                guard ref.id == marker, !withdrawn.contains(phrase) else { return false }
                let date = Self.absoluteKey(ref.date)
                return key == date || key == date.dropFirst(5)
            }
            return agrees ? literal : literal + "（要確認）"
        }
        if explicitDates.contains(key) { return literal }
        // URL、型番、分数などは期限とみなさない。
        if before.contains(/(?:https?:\/\/|[\w-]+[-_])\S*$/) { return literal }
        if literal.contains("/") && literal.count <= 5 && !line.hasPrefix("|") {
            return literal
        }
        return "要確認"
    }

    /// 同じタスク名が明記された場合に限って本文と表を照合。類似語からの推定で別の予定を結び付けない。
    private static func checkRepeatedTasks(_ lines: [String]) -> [String] {
        guard lines.contains(where: { $0.contains("|") && $0.contains("期限") }) else { return lines }
        var result = lines
        var deadlines = [String: Set<String>]()
        var rows = [(index: Int, name: String)]()
        for (index, line) in lines.enumerated() where line.hasPrefix("|") {
            let cells = line.components(separatedBy: "|")
            guard cells.count == 6, let date = singleDate(cells[3]) else { continue }
            let name = cells[1].trimmingCharacters(in: .whitespaces)
            guard name.count >= 2 else { continue }
            deadlines[name, default: []].insert(date)
            rows.append((index, name))
        }
        for line in lines where !line.hasPrefix("|") {
            for sentence in line.split(separator: "。") {
                guard let date = singleDate(String(sentence)) else { continue }
                for name in Array(deadlines.keys) where sentence.contains(name + "は") || sentence.contains(name + "の期限")
                {
                    deadlines[name]?.insert(date)
                }
            }
        }
        for row in rows where (deadlines[row.name]?.count ?? 0) > 1 {
            var cells = lines[row.index].components(separatedBy: "|")
            cells[3] = " 要確認（期限の記載が不一致） "
            result[row.index] = cells.joined(separator: "|")
        }
        return result
    }

    private static func singleDate(_ text: String) -> String? {
        let dates = text.matches(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/)
        guard dates.count == 1, let first = dates.first else { return nil }
        return String(first.output)
    }
}
