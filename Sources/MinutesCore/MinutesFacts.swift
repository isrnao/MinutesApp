import Foundation

/// 議事録のうち、アプリが確かな値を持っている項目（参加者・会議名）。生成モデルに任せず、生成の後に書き直す。
package enum MinutesFacts {
    private static let headingPrefix = "# 議事録 - "
    private static let participantsHeading = "## 参加者"

    // MARK: 参加者

    /// 「## 参加者」の中身を、文字起こしの行頭の話者ラベルから作り直す。
    /// 生成モデルは、発言に出ただけの人を足したり、話者を落としたりする。ラベルへの併記（「大野（SPEAKER_1）」）だけは活かす。
    /// 節が無いとき（利用者のテンプレート）や、文字起こしに話者ラベルが無いときは変えない。
    package static func replacingParticipants(in minutes: String, transcript: String) -> String {
        let labels = speakerLabels(in: transcript)
        guard !labels.isEmpty else { return minutes }
        var lines = minutes.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let headings = headingIndices(lines)
        guard let heading = headings.first(where: { trimmed(lines[$0]) == participantsHeading }) else { return minutes }
        // 小見出しや区切り線の先は、ほかの内容かもしれないので触らない。
        let next = headings.first { $0 > heading } ?? lines.count
        let end = lines[(heading + 1)..<next].firstIndex { trimmed($0) == "---" } ?? next
        let section = (heading + 1)..<end
        // 前後の空行は残す。
        let first = section.first { !trimmed(lines[$0]).isEmpty } ?? section.lowerBound
        let last = section.last { !trimmed(lines[$0]).isEmpty }
        let body = first..<(last.map { $0 + 1 } ?? first)
        let written = annotations(in: lines[body], labels: labels)
        lines.replaceSubrange(body, with: labels.map { "- " + (written[$0] ?? $0) })
        return lines.joined(separator: "\n")
    }

    /// 行頭の話者ラベル（最初に出た順）。ラベルの付いた行が半分に満たなければ、発言の中の「:」とみなして空を返す。
    /// `PromptContext` が「話者ラベルがない」とみなす文字起こしは、必ずここに含まれる。
    static func speakerLabels(in transcript: String) -> [String] {
        var lines = 0
        var labeled = 0
        var labels: [String] = []
        for line in transcript.split(whereSeparator: \.isNewline) {
            guard let match = line.prefixMatch(of: /^\[(?:\d+:)?\d{1,2}:\d{2}\]\s*(.*)$/) else { continue }
            lines += 1
            guard let label = match.1.prefixMatch(of: /^([^:：\s][^:：\n]{0,40}?):\s/) else { continue }
            labeled += 1
            let name = trimmed(label.1)
            if !labels.contains(name) { labels.append(name) }
        }
        return labeled * 2 >= lines ? labels : []
    }

    /// ラベルごとの、併記つきの書き方。1 つに決まらないものは入れない。
    private static func annotations(in lines: ArraySlice<String>, labels: [String]) -> [String: String] {
        var found: [String: [(text: String, note: String)]] = [:]
        for line in lines {
            let text = trimmed(line.replacing(/^\s*[-*+]\s+/, with: ""))
            let plain = text.replacing(/[*`\\]/, with: "")
            // 「名前（ラベル）」か「ラベル（補足）」の形だけ。何人も並べた行や、2 つ以上の併記は使わない。
            guard let match = plain.wholeMatch(of: /([^（）()、，,\/／]+)[（(]([^（）()、，,\/／]+)[）)]/) else { continue }
            let (head, inside) = (withoutHonorific(match.1, labels), withoutHonorific(match.2, labels))
            let label: String
            let note: String
            switch (labels.contains(head), labels.contains(inside)) {
            case (true, false): (label, note) = (head, inside)
            // 名前のラベルが括弧の中にある行は、別の人の説明かもしれない。
            case (false, true) where isGeneric(inside): (label, note) = (inside, head)
            default: continue
            }
            // 文字起こしに無い番号のラベルは、生成モデルが作ったもの。
            guard !isGeneric(note) else { continue }
            found[label, default: []].append((text, note))
        }
        var result: [String: String] = [:]
        for (label, candidates) in found where candidates.count == 1 {
            // 同じ名前が別の番号にも付いていれば、どちらが本人か分からない。
            let shared =
                isGeneric(label)
                && found.contains { other, notes in
                    other != label && isGeneric(other) && notes.contains { $0.note == candidates[0].note }
                }
            if !shared { result[label] = candidates[0].text }
        }
        return result
    }

    /// 人の名前ではないラベル。
    private static func isGeneric(_ label: String) -> Bool {
        label.wholeMatch(of: /(?:(?:[RM]_)?SPEAKER[_ ]?\d+|Me|Remote|UNKNOWN)/.ignoresCase()) != nil
    }

    private static func withoutHonorific(_ text: Substring, _ labels: [String]) -> String {
        let name = trimmed(text)
        return labels.contains(name) ? name : name.replacing(/(?:さん|様|氏)$/, with: "")
    }

    // MARK: 会議名

    /// 最初の見出しが「# 議事録 - 」で始まれば、会議名を差し替える。会議名が具体的でなければ、生成モデルの見出しを残す。
    package static func replacingTitle(in minutes: String, with title: String?) -> String {
        guard let title = title.flatMap(specificTitle) else { return minutes }
        var lines = minutes.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = headingIndices(lines).first, lines[first].hasPrefix(headingPrefix) else { return minutes }
        lines[first] = headingPrefix + title
        return lines.joined(separator: "\n")
    }

    /// 生成モデルが見出しに付けた会議名。ファイルの名前に使う。会議名になっていなければ nil。
    package static func title(in minutes: String) -> String? {
        let lines = minutes.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = headingIndices(lines).first, lines[first].hasPrefix(headingPrefix) else { return nil }
        return named(lines[first].dropFirst(headingPrefix.count))
    }

    /// 生成モデルが会議名を付けられなかった（「不明」など）ときに、最初の議題で補う。補えなければそのまま返す。
    /// 独自のテンプレートでも効くよう、生成の指示だけに頼らない。
    package static func fillingTitle(in minutes: String) -> String {
        guard title(in: minutes) == nil else { return minutes }
        var lines = minutes.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let headings = headingIndices(lines)
        guard let first = headings.first, lines[first].hasPrefix(headingPrefix) else { return minutes }
        for index in headings where lines[index].hasPrefix("### ") {
            // 「議題1: 」や「1. 」のような番号は、会議名に要らない。
            let topic = lines[index].dropFirst(4).replacing(/^\s*(?:議題\s*)?\d+\s*[.．:：、)）]\s*/, with: "")
            guard let title = named(topic) else { continue }
            lines[first] = headingPrefix + title
            return lines.joined(separator: "\n")
        }
        return minutes
    }

    /// 生成モデルの付けた名前。英数字だけの名前も、ファイル名ではないので使う。
    private static func named(_ text: some StringProtocol) -> String? {
        let title = trimmed(text)
        let empty =
            /(?:会議|会議名|会議録|議事録|ミーティング|打ち?合わ?せ|議題|題名|不明|未定|無題|なし|特になし|Unknown|Untitled|N\/A)(?:\s*[（(].*)?/
        guard title.contains(where: \.isLetter), !title.hasPrefix("["),
            title.wholeMatch(of: empty.ignoresCase()) == nil
        else { return nil }
        return title
    }

    /// 録音や取り込みの題名から、見出しに書ける会議名を取り出す。
    /// 一般名・アプリの画面名・ファイル名らしいものは nil。迷うものも nil にして、生成モデルの見出しに任せる。
    package static func specificTitle(_ raw: String) -> String? {
        var title = trimmed(raw.replacing(/\s+/, with: " "))
        title = title.replacing(/\ \| Microsoft Teams(?: \(work or school\))?$/, with: "")
        title = title.replacing(/\ - Zoom$/, with: "")
        // Teams の参加前の画面。
        title = trimmed(title.replacing(/^(?:会議への参加|会議に参加|Join meeting) \|\ /.ignoresCase(), with: ""))
        guard title.contains(where: \.isLetter) else { return nil }

        // 残った「 | 」は、チャットや予定表などの画面名（「チャット | 相手の名前」）。
        if title.contains(" | ") { return nil }
        // Slack の題名は、チャンネルとワークスペースの名前。
        if title.hasSuffix(" - Slack") { return nil }
        // 「<アプリ> Call」（手動の録音と、題名を読めなかった会議）。
        if title.contains(/(?:^| )Call$/.ignoresCase()) { return nil }
        // アプリの名前と、会議名を付けなかったときの題名。
        if let rest = title.wholeMatch(of: /(?:Microsoft Teams|zoom\.us|Zoom|Slack)(.*)/.ignoresCase())?.1 {
            let screen =
                /(?:\(work or school\)|Meeting|Webinar|Workplace|会議|ミーティング|ウェビナー|ハドル|Huddle|(?:share|floating) .*)?/
            if trimmed(rest).wholeMatch(of: screen.ignoresCase()) != nil { return nil }
        }
        if title.contains(/(?:Zoom ?(?:Meeting|ミーティング)|Personal Meeting Room|パーソナル ?ミーティング ?ルーム)$/.ignoresCase()) {
            return nil
        }
        if title.contains(/^(?:Meeting|Call) with |との(?:会議|通話|ミーティング)$/.ignoresCase()) { return nil }
        let common =
            /(?:今すぐ)?(?:会議|ミーティング|打ち?合わ?せ|定例|定例会|定例会議|通話|議事録|会議への参加|会議に参加|チャット|予定表|カレンダー|アクティビティ|ハドル|設定|参加者|ホーム|無題)|Meet now|New meeting|Join meeting/
        if title.wholeMatch(of: common.ignoresCase()) != nil { return nil }
        // 取り込んだファイルの名前。空白のない英数字だけの題名も、ファイル名と区別できない。
        if title.wholeMatch(of: /[\x21-\x7E]+/) != nil || title.contains(/^\d{6}/) { return nil }
        if title.contains(/\.(?:wav|m4a|mp3|mp4|mov|aac|flac|caf|txt)$/.ignoresCase()) { return nil }
        let recording =
            /(?:新規|新しい|New )?(?:録音|録画|音声|ボイスメモ|Recording|Voice Memo|Audio)[\s\d_\-:().年月日時分秒]*/
        if title.wholeMatch(of: recording.ignoresCase()) != nil { return nil }
        return title
    }

    // MARK: 共通

    /// 見出しの行。コードフェンスの中は数えない。
    private static func headingIndices(_ lines: [String]) -> [Int] {
        var fenced = false
        return lines.indices.filter { index in
            let line = trimmed(lines[index])
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fenced.toggle()
                return false
            }
            return !fenced && lines[index].prefixMatch(of: /#{1,6}\s/) != nil
        }
    }

    private static func trimmed(_ text: some StringProtocol) -> String {
        text.trimmingCharacters(in: .whitespaces)
    }
}
