import Foundation

extension RelativeDateResolver {
    /// 原文にもある具体日と曜日の矛盾は、どちらを訂正すべきか推測しない。
    /// 年を省いた場合は、会議の当月か翌月についてだけ条件付きで示す。
    private func checkWeekday(_ text: String) -> String {
        guard let day, let year = Int(day.prefix(4)), let month = Int(day.dropFirst(5).prefix(2)) else { return text }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let weekdays = Array("日月火水木金土")
        var result = text
        let pattern = /(?:([0-9]{4})年)?([0-9]{1,2})月([0-9]{1,2})日の?([日月火水木金土])曜日?/
        for match in text.matches(of: pattern).reversed() {
            guard !text[..<match.range.lowerBound].contains(/[0-9年]$/), let m = Int(match.2), let d = Int(match.3),
                !text[match.range.upperBound...].hasPrefix("（要確認"),
                explicitDates.contains(Self.absoluteKey(String(match.output.0.prefix { $0 != "日" })))
            else { continue }
            let y: Int
            if let explicit = match.1, let number = Int(explicit) {
                y = number
            } else if m == month || m == month % 12 + 1 {
                y = m < month ? year + 1 : year
            } else {
                continue
            }
            guard let date = calendar.date(from: DateComponents(year: y, month: m, day: d)),
                calendar.component(.month, from: date) == m, calendar.component(.day, from: date) == d
            else { continue }
            let actual = weekdays[calendar.component(.weekday, from: date) - 1]
            if String(actual) != match.4 {
                let note = match.1 == nil ? "（要確認・\(y)年なら\(actual)曜）" : "（要確認・暦では\(actual)曜）"
                result.insert(contentsOf: note, at: match.range.upperBound)
            }
        }
        return result
    }

    /// 生成済みの標準議事録だけを検査する。本文の引用や添付する原文から期限を推定しない。
    package func complete(_ markdown: String) -> String {
        return checkCoverage(validate(markdown))
    }

    func checkCoverage(_ validated: String) -> String {
        let body = checkWeekday(validated)
        guard body.contains(/(?m)^## (?:タスク|決定事項)\s*$/), !references.isEmpty else { return body }
        var lines = body.components(separatedBy: "\n")
        let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "## タスク" })
        let table = header.map { lines.dropFirst($0 + 1).prefix { !$0.hasPrefix("## ") } } ?? []
        let deadlines = table.compactMap { line -> String? in
            let cells = line.split(separator: "|", omittingEmptySubsequences: false)
            guard cells.count == 6, cells.first?.isEmpty == true else { return nil }
            return String(cells[3])
        }
        var checks = [String]()
        var noted = Set<String>()
        var lastMeetingTail = ""
        let indexed = Dictionary(uniqueKeysWithValues: references.values.map { ($0.id, $0) })
        var meetings = [(reference: Reference, time: String, detail: String, definite: Bool)]()
        for line in annotated.split(separator: "\n") where line.contains(prefix) {
            let timestamp = line.firstMatch(of: /^\[(?:\d+:)?\d{1,2}:\d{2}\]/).map { String($0.output) } ?? ""
            let location = timestamp.isEmpty ? "" : " " + timestamp
            for sentence in line.split(whereSeparator: { "。！？?!".contains($0) }) {
                for match in sentence.matches(of: /【D+[0-9]+】/) {
                    let token = String(match.output)
                    guard token.hasPrefix(prefix), let ref = indexed[token],
                        !withdrawn.contains(Self.key(ref.phrase))
                    else { continue }
                    let left = sentence[..<match.range.lowerBound]
                    let right = sentence[match.range.upperBound...]
                    let phrase =
                        left.firstMatch(of: /(?:再来週|来週|今週)?の?[月火水木金土日]曜日?$/).map { String($0.output) } ?? ref.phrase
                    let context = left.dropLast(phrase.count)
                    if context.contains(/次回(?:の)?(?:会議|打ち合わせ|ミーティング|定例会?|日程)?(?:の?日程)?(?:は|を|[：:])\s*$/) {
                        let detail = right.prefixMatch(
                            of: /^[、, ]*(?:同じ)?(?:時間|時刻|[0-9０-９]{1,2}時(?:半|[0-9０-９]{1,2}分)?)/)
                        let clock =
                            detail.map { String($0.output).trimmingCharacters(in: CharacterSet(charactersIn: "、, ")) }
                            ?? ""
                        let ending = right.dropFirst(detail?.output.count ?? 0)
                        let following = annotated[match.range.upperBound...].dropFirst(right.count).first
                        let definite =
                            !context.contains(/仮に|もし|暫定|仮ですが|仮で|未定|候補|予定では|例えば|たとえば|希望では/) && following != "?"
                            && following != "？"
                            && ending.contains(
                                /^(?:から)?(?:でお願いします|に決定(?:しました|です)?|にします|です|に開催します)[、, ]*$/)
                        lastMeetingTail = String(annotated[match.range.upperBound...])
                        meetings.append((ref, location, clock, definite))
                        continue
                    }
                    let deadline = right.contains(
                        /^(?:まで|には(?:お出し|提出|送|完成|納品|完了)|(?:に|中に)(?:お?出し|提出|共有|確認|直し|送|納品|作成|発行|連絡|修正)|やって|修正)/)
                    guard deadline || phrase.hasSuffix("週中") else { continue }
                    guard !right.contains(/^(?:まで)?(?:ではなく|じゃなく|に変更しない|は中止|は撤回)/),
                        !deadlines.contains(where: { $0.contains(ref.date) }),
                        noted.insert(ref.date).inserted
                    else { continue }
                    checks.append("期限の発言\(location)「\(phrase)」に対応するタスクと期限を確認してください。")
                }
            }
        }
        if let next = meetings.last {
            let dates = Set(meetings.map { $0.reference.date })
            // 「公開日は1月20日で、次回会議も決定」の公開日を次回日程と比較しない。
            let statements = lines.flatMap { $0.split(separator: "。") }.compactMap { sentence -> Substring? in
                guard let m = sentence.firstMatch(of: /次回(?!まで|以降|に持ち越)/) else { return nil }
                return sentence[m.range.lowerBound...]
            }.filter {
                $0.contains(/(?:[0-9]{4}-[0-9]{2}-[0-9]{2}|[0-9]+月[0-9]+日|要確認|未定|中止|延期|候補|見送り)/)
            }
            let uncertain =
                lastMeetingTail.contains(prefix)
                || lastMeetingTail.contains(/[0-9０-９]+月[0-9０-９]+日|[0-9]{4}-[0-9]+-[0-9]+/)
                || lastMeetingTail.contains(
                    /(?:中止|キャンセル|延期|未定|撤回|仮押さえ|取り消し|再調整|リスケ|保留|やっぱり|訂正|見送り|変更|なしに|仮です|候補|再検討|やめ|取りやめ|取り止め|都合が悪|難し|違い|ではなく|じゃなく|無理|待って|できません|別の日|別日)/
                )
            if statements.isEmpty && dates.count == 1 && meetings.allSatisfy(\.definite)
                && Set(meetings.map(\.detail)).count == 1 && !uncertain,
                let decision = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "## 決定事項" })
            {
                let clock = next.detail.isEmpty ? "" : "、" + next.detail
                lines.insert("- 次回会議は\(next.reference.phrase)（\(next.reference.date)）\(clock)。", at: decision + 1)
            } else if dates.count > 1 || statements.isEmpty
                || statements.contains(where: { !$0.contains(next.reference.date) })
            {
                checks.append("次回日程の発言\(next.time)と決定内容を確認してください。")
            }
        }
        if !checks.isEmpty && !lines.contains("## 要確認") {
            lines.append("\n## 要確認\n" + checks.map { "- " + $0 }.joined(separator: "\n"))
        }
        return lines.joined(separator: "\n")
    }
}
