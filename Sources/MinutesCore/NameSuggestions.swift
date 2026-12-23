import Foundation

/// 名前付けの画面で、照合で名前が決まらなかった話者に出す候補の名前。画面ではラベルとして並べ、押すと名前の欄に入る。
/// 候補は出すだけで、名前を決めるのは人（違う名前のまま確定すると、その人の声として覚えてしまうため）。
package enum NameSuggestions {
    /// 会話の中で「〜さん」と呼ばれた名前。多く呼ばれた順、同じ数なら先に出た順。
    ///
    /// 続いた漢字か、続いたカタカナだけを名前とみなす（ひらがなを含めると、前の語とつながって名前の頭が分からない）。
    /// `Tuning` の長さの上限を超えるものは、前の語とつながったもの（「営業部田中さん」など）とみなして捨てる。
    package static func mentionedNames(in segments: [TranscriptSegment]) -> [String] {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for segment in segments {
            for name in namesBeforeHonorific(in: segment.text) {
                if counts[name] == nil { order.append(name) }
                counts[name, default: 0] += 1
            }
        }
        // 並べ替えは同じ数のときの順を保証しないので、出た順も比べる。
        return order.enumerated()
            .sorted { lhs, rhs in
                let (left, right) = (counts[lhs.element] ?? 0, counts[rhs.element] ?? 0)
                return left == right ? lhs.offset < rhs.offset : left > right
            }
            .map(\.element)
    }

    /// ラベルごとの候補。照合で名前が決まったラベルは入れない。声の近い人、会話で呼ばれた名前の順に並べ、
    /// ほかの話者に当てた名前は後ろへ回す（話者分離が 1 人を 2 人に分けることがあるので、消しはしない）。
    ///
    /// - Parameter known: 覚えている人の名前。「佐藤 花子」の声を覚えているのに、呼ばれた「佐藤」を候補に出すと、
    ///   同じ人が別の人として覚えられる。そのため、覚えている名前に置き換えて出す。
    package static func candidates(for request: NamingRequest, mentioned: [String], known: [String]) -> [String:
        [String]]
    {
        let assigned = Set(request.matches.values.filter(\.isMatched).map(\.assignedName))
        var result: [String: [String]] = [:]
        for label in request.labels {
            guard let match = request.matches[label], !match.isMatched else { continue }
            let voices = match.topCandidates.filter(\.isComparable).map(\.name)
            let called = unique(mentioned.flatMap { knownNames(for: $0, in: voices + known) })
            let names = unique(voices + called.prefix(Tuning.maxMentionedNames))
            result[label] = names.filter { !assigned.contains($0) } + names.filter(assigned.contains)
        }
        return result
    }

    /// 呼ばれた名前に当たる、覚えている名前。同じ名前があるか、当たる人がいなければ、呼ばれた名前のまま。
    private static func knownNames(for called: String, in known: [String]) -> [String] {
        if known.contains(called) { return [called] }
        let full = known.filter { isFamilyName(called, of: $0) }
        return full.isEmpty ? [called] : full
    }

    /// `called` が `full` の名字か。空白で区切った名前は確か。区切りが無い名前は、「森」と「森田」を同じ人に
    /// しないよう、どちらも 2 文字以上のときだけ名字とみなす（「田中」と「田中太郎」）。
    private static func isFamilyName(_ called: String, of full: String) -> Bool {
        guard full.hasPrefix(called) else { return false }
        let rest = full.dropFirst(called.count)
        return rest.first?.isWhitespace == true || (called.count >= 2 && rest.count >= 2)
    }

    /// 「さん」の前の名前。
    private static func namesBeforeHonorific(in text: String) -> [String] {
        var names: [String] = []
        var rest = text[...]
        while let honorific = rest.range(of: "さん") {
            let before = rest[..<honorific.lowerBound]
            if let name = trailingName(of: before) { names.append(name) }
            rest = rest[honorific.upperBound...]
        }
        return names
    }

    private static func trailingName(of text: Substring) -> String? {
        let kanji = trailing(text, while: isKanji)
        if !kanji.isEmpty {
            return kanji.count <= Tuning.maxMentionedKanjiName && !notNames.contains(kanji) ? kanji : nil
        }
        // カタカナ 1 文字は、言いよどみや誤変換の見込み。
        let katakana = trailing(text, while: isKatakana)
        guard (2...Tuning.maxMentionedKatakanaName).contains(katakana.count), !notNames.contains(katakana) else {
            return nil
        }
        return katakana
    }

    private static func trailing(_ text: Substring, while isPart: (Character) -> Bool) -> String {
        String(text.reversed().prefix(while: isPart).reversed())
    }

    private static func isKanji(_ character: Character) -> Bool {
        character == "々" || character == "ヶ"
            || character.unicodeScalars.allSatisfy { $0.properties.isIdeographic && $0.value != 0x3007 }
    }

    private static func isKatakana(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0x30A1...0x30FA).contains($0.value) || $0.value == 0x30FC }
    }

    private static func unique(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { seen.insert($0).inserted }
    }

    /// 「さん」が付いても、人の名前ではない語。
    private static let notNames: Set<String> = [
        "皆", "客", "奥", "嫁", "旦那", "娘", "息子", "父", "母", "兄", "姉", "祖父", "祖母", "子", "孫", "親御", "隣", "大家", "医者",
        "業者", "担当", "担当者", "先方", "店員", "学生", "患者", "職人", "新人", "社長", "部長", "課長", "営業", "総務", "経理", "人事",
        "広報", "法務", "開発", "シス", "メーカー", "ベンダー", "クライアント", "パートナー", "ユーザー", "スタッフ", "オーナー",
        "マネージャー", "デザイナー", "エンジニア",
    ]
}

extension VoiceMatcher.Candidate {
    /// 声の距離を比べられたか。声の特徴の形（次元）が違う古い声や、声の無い項目は、近さの順に意味が無い。
    package var isComparable: Bool { distance < VoiceMatcher.farthest }
}

extension [KnownVoice] {
    /// 名前付けの画面で選べる、覚えている人の名前。最近の会議で確かめた順、同じなら名前の順。
    package var selectableNames: [String] {
        filter { !$0.isSynthetic }
            .sorted { lhs, rhs in
                let (left, right) = (lhs.lastUsed ?? .distantPast, rhs.lastUsed ?? .distantPast)
                return left == right ? lhs.name < rhs.name : left > right
            }
            .map(\.name)
    }
}
