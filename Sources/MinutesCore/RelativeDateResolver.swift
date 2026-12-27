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
    /// 習慣や候補など、特定の日とは言えない使われ方もした曜日。
    let undated: Set<String>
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
        var skipped = Set<String>()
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
                // 曜日だけの表現は、特定の日を指すと読める場合に限って番号を付ける。
                if Self.isBareWeekday(key) {
                    let use = Self.weekdayUse(before: transcript[..<range.lowerBound], after: rest)
                    if use != .deadline && use != .planned {
                        skipped.insert(key)
                        continue
                    }
                }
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
        undated = skipped
    }
}

// MARK: - 曜日だけの表現の使われ方

extension RelativeDateResolver {
    enum WeekdayUse {
        /// 毎週の習慣、曜日の並列、会議日より先の期間に続く曜日。日付にしない。
        case recurring
        /// 期限、次回日程、曜日だけの返事や表の欄。
        case deadline
        /// 「木曜にしましょう」「金曜に送ります」など、1 回の予定。
        case planned
        /// どちらとも言えない。誤った日付のほうが害が大きいので、日付にしない。
        case unclear
    }

    static func isBareWeekday(_ key: String) -> Bool { key.count == 2 && key.hasSuffix("曜") }

    private static let someWeekday = "[月火水木金土日]曜日?"
    private static let clock = "(?:午前|午後)?の?[0-9０-９]{1,2}時(?:半|[0-9０-９]{1,2}分)?(?:頃|ごろ)?"
    private static let partOfDay = "(?:の?(?:" + clock + "|朝(?:イチ|一番?)?|午前中?|午後|夕方|昼|夜))?"
    private static let filler = "[、, 　]*(?:(?:えっと|えーと|ええと|あの|え)[、, 　]*)?"
    private static let every =
        "毎(?:週|月|回|朝|日)|隔週|いつも(?!お世話)|普段|ふだん|次回(?:以降|から)"
        + "|(?<![今来先翌毎0-9０-９])週(?:に|間に)?[0-9０-９一二三四五六](?!週?間|目)"
    private static let later =
        "(?:年明け|年度明け|新年度|来年度?|来期|再?来月|翌月|(?<![0-9０-９])[0-9０-９]{1,2}月)(?:から|以降|に入|になったら|は|[、,])"
    private static let pair = "(?:と|や|・|から|〜|～|および|及び)"
    private static let clauseEnd = "(?:ですが|ますが|ましたが|けれども|けれど|けど|ので|ため|別に)[、, 　]*"
    private static let dueNoun = "(?:期限|期日|締め?切り?|〆切|納期)"
    /// 「納品日は金曜」「見積書は金曜で」のように、期限か 1 回の予定を指す主語。「会議は金曜」は習慣とも読めるが、
    /// 習慣なら「毎週」「定例」などが付くとみなす。
    private static let dueSubject =
        "(?:" + dueNoun + "|締め日|(?:公開|納品|提出|発売|開催|実施|入稿|校了|開始|リリース)日?"
        + "|打ち?合わ?せ|会議|ミーティング|資料|原稿|初稿|見積もり|見積書?|請求書|報告書?|回答|返事|それ)"
    /// これからすること。「〜ています」「〜てます」は習慣なので含めない。
    private static let will = "[^、,]{0,18}(?<!って|いて|んで|して|てい|でい|ており|でおり)(?:ます|ましょう)(?!か)"
    private static let ask =
        "[^、,]{0,20}(?:ください|下さい|もらえ(?:ます|れば)|いただけ(?:ます|れば)|お願い(?!し(?:た|まし)))"

    private static func has(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// 同じ文（表なら同じ欄）の前後だけを見て決める。文字起こしと議事録の両方に使う。
    static func weekdayUse(before: Substring, after: Substring) -> WeekdayUse {
        func isBreak(_ c: Character) -> Bool { c.isNewline || "。！？!?|".contains(c) }
        // 番号と、添えられた日付は、前後の言い回しの判定から外す。
        func plain(_ text: Substring) -> String {
            text.replacingOccurrences(
                of: "【D+(?:[0-9０-９]+|番号)】|[（(][^（）()]*(?:[0-9]|要確認)[^（）()]*[）)]", with: "", options: .regularExpression)
        }
        let near = before.suffix(160)
        let left = String(
            plain(near[(near.lastIndex(where: isBreak).map(near.index(after:)) ?? near.startIndex)...]).suffix(80))
        let right = String(plain(after.prefix(120).prefix { !isBreak($0) }).prefix(60))
        // 「金曜、送ります」「金曜に、改めて送ります」の読点は、続きの言い方を見るときだけ外す。
        let joined = right.replacingOccurrences(
            of: "^(" + partOfDay + "(?:には?|で|まで)?)[、, 　]+", with: "$1", options: .regularExpression)
        func follows(_ patterns: String...) -> Bool {
            has("^" + partOfDay + "(?:" + patterns.joined(separator: "|") + ")", in: joined)
        }
        // 「毎週やっていますが、次回は金曜」の前半を、後半の判定に持ち込まない。
        var clauseLeft = left
        while let end = clauseLeft.range(of: clauseEnd, options: .regularExpression) {
            clauseLeft = String(clauseLeft[end.upperBound...])
        }
        let clauseRight =
            right.range(of: clauseEnd, options: .regularExpression).map { String(right[..<$0.lowerBound]) } ?? right

        if has(someWeekday + partOfDay + pair + filler + "$", in: left) || has("[月火水木金土日]・$", in: left)
            || has("^" + partOfDay + pair + filler + someWeekday, in: right) || has("^(?:ごと|のたび)", in: right)
        {
            return .recurring
        }
        let until = follows("(?:中|いっぱい)?まで", "中(?:に|で|は|$)", "いっぱい", "を(?:目処|目途|めど|メド|目標|目安)に")
        let next =
            has(
                "次回の?(?:会議|打ち?合わ?せ|ミーティング|定例会?|日程)?(?:の?日程)?(?:は|を|[：:])" + filler + "(?:" + someWeekday
                    + "(?:か|または)[、, 　]*)?$", in: left)
            // 「次は」は話題の切り替えにも使うので、日程の言い方が続くときだけ。
            || has("次の?(?:会議|打ち?合わ?せ|ミーティング|回)?は" + filler + "$", in: left) && follows("(?:から)?(?:です|で|に)", "$")
        if until || next {
            if has(every, in: clauseLeft) || has(every, in: clauseRight) { return .recurring }
            // 「4月から使う資料を金曜までに」は期限。「年明けは、金曜までに」は先の期間の話。
            if has(later + "は?[、, 　]*$", in: clauseLeft) { return .recurring }
            return .deadline
        }
        if has(every, in: left) || has(every, in: right) || has(later, in: clauseLeft) { return .recurring }
        // 「金曜か木曜で考えます」。次回日程の候補は、確認を促すのに番号が要るので、上で先に決める。
        if has(someWeekday + partOfDay + "(?:か|でも)" + filler + "$", in: left)
            || has("^" + partOfDay + "(?:か|でも)" + filler + someWeekday, in: right)
        {
            return .unclear
        }
        // 「金曜の定例で報告します」は、次の 1 回のこと。
        if has("^の定例(?:会議?)?(?:で|に|まで)(?:" + will + "|" + ask + ")", in: right) { return .planned }
        // 「定例は火曜」「水曜に共有しています」「水曜、木曜は」。
        let habit =
            "^(?:(?!ます|まし|ので|から|けど).){0,30}?(?<!予定し|思っ|考え|言っ|聞い|なっ|立|建|当|充|育|捨)て(?:い|お)?(?:ます|る|り)(?!予定|はず|見込)"
        if has("定例|定期", in: left + right) || has(habit, in: right)
            || has(someWeekday + "[、,]" + filler + "$", in: left) || has("^[、,]" + filler + someWeekday, in: right)
        {
            return .recurring
        }
        if has(dueNoun + "(?:は|が|を|[：:])?" + filler + "$", in: left) || follows("[がのを]" + dueNoun) { return .deadline }
        if has(dueSubject + "(?:は|が|[：:])" + filler + "$", in: left),
            follows("(?:です|で(?!も)|に(?:なり|決|変更|し)|$)")
        {
            return .deadline
        }
        // 曜日だけの返事、箇条書きや表の欄、ほかの日付との列挙。
        if has("(?:^|[、,：:\\s])$", in: left) && has("^(?:です(?:ね|よ)?)?[ 　*]*(?:$|[、,][ 　]*(?:今週|来週|再来週))", in: right) {
            return .deadline
        }
        if follows("(?:から)?[にで]" + ask) { return .planned }
        // 希望・仮定・候補、済んだこと。
        if has("^[^、,]{0,20}(?:たい|かと?思|かな|かも|れば|たら|なら|検討|候補|調整|空い|どう)", in: right) { return .unclear }
        let past = "(?:ました|でした|だった|んだ|[っいしえけめせん見来出]た(?![いらめだし]))"
        if has("^(?:に|は|の)(?!決|変更|なり)[^、,]{0,20}" + past, in: right) { return .unclear }
        let planned = follows(
            "には(?:お出し|提出|送|完成|納品|完了)",
            "(?:に|中に)(?:お?出し|提出|共有|確認|直し|送|納品|作成|発行|連絡|修正)",
            "(?:から)?(?:に|で)(?:します|しましょう|決定|決ま|確定|変更|お願い|いきま|なり)",
            "(?:から|[にで]|の[^、,は]{1,12}(?:で|に))" + will,
            "(?:に|で(?!す))[^、,]{0,14}[うくすつむるぐぶ](?:ね|よ|よね|から|ので|つもり|感じ|形|はず|$)",
            "(?![はもがのを])" + will, "には?(?:必ず|絶対)", "に[^、,]{0,12}(?:そうです|で$)", "(?:に|は|の)?[^、,]{0,16}予定(?:です|で|と|$)",
            "で(?:$|大丈夫|いい|よい|良い|よろし|OK)",
            "やって|修正|の?(?:リリース|公開|納品|提出|必着|締め(?:切り?)?|〆切?)(?:で|に|です|$)")
        return planned ? .planned : .unclear
    }
}
