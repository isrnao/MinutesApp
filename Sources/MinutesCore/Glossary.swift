import Foundation

/// 用語集の 1 件。誤認の形は登録しない（読みの近さで探し、文脈の判定は LLM に任せる）。
package struct GlossaryEntry: Sendable, Equatable, Codable {
    /// 正式な書き方。
    package var term: String
    /// 読み・意味・所属など。「ポップ。店頭に設置する販促物」のように、かなの読みを先頭に書くと読みとして使う
    /// （言い方が複数あれば「ピーオーシー、ポック。概念実証」のように「、」で並べる）。
    /// 英単語に化ける用語は、「ルーム、room。…」のように、その英字も読みの後に並べる。
    package var note: String

    package init(term: String, note: String = "") {
        self.term = term
        self.note = note
    }

    private enum CodingKeys: String, CodingKey { case term, note }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        term = try container.decode(String.self, forKey: .term)
        note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
    }

    /// 補足の先頭（最初の「。」まで）。
    private var head: Substring {
        note.prefix { $0 != "。" && !$0.isNewline }.trimmingPrefix(/(読み方?|よみ)\s*(は|[:：])\s*/)
    }

    /// 補足の先頭に並ぶ、かなの読み。無ければ、日本語の用語はその言葉から推定する。
    /// 英字だけの用語は、つづりから言い方が決まらない（PoC は「ピーオーシー」とも「ポック」とも言う）ので推定しない。
    var readings: [String] {
        let aliases = aliases
        let written = head.split(whereSeparator: { "、,，/／・ 　".contains($0) })
            .map(String.init).filter { !aliases.contains($0) }.prefix(while: Self.isReading)
        if !written.isEmpty { return Array(written) }
        return term.contains(where: { Phonetics.isKana($0) || Phonetics.isKanji($0) }) ? [term] : []
    }

    /// 補足の先頭に、かなの読みに続けて「、」で並べた英字の別表記（Loom の「room」）。
    /// 「ラグ、LLM、検索の仕組み」のような説明の中の英字を拾わないよう、「。」までが読みと別表記だけのときに限る。
    var aliases: [String] {
        let parts = head.split(whereSeparator: { "、,，".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parts.first, Self.isReading(first),
            parts.allSatisfy({ Self.isReading($0) || Self.isAlias($0) })
        else { return [] }
        return parts.filter(Self.isAlias)
    }

    private static func isAlias(_ text: String) -> Bool {
        text.count >= 2 && text.contains(where: Phonetics.isLatin)
            && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// 1 字ずつ読む略語とみなす、英字だけの用語（「RFP」「PoC」）。「Loom」のような単語は含めない。
    /// 2 字の略語は音が短く、「pc」と「EC」のように偶然に近くなるので、英字どうしは別表記だけで比べる。
    var isAcronym: Bool {
        Self.acronymLength.contains(term.count) && term.allSatisfy(Phonetics.isLatin)
            && term.count(where: \.isUppercase) >= 2
    }
    static let acronymLength = 3...6

    /// 「PoC」「RAG」のように、子音・母音・子音の 3 文字の略語は、1 語として読む言い方（ポック、ラッグ）も加える。
    /// 補足に「ピーオーシー」としか無いと、「ドック」が読みの近い別の用語（POP）に当たってしまうため。
    var spelledReading: String? {
        guard let match = term.lowercased().wholeMatch(of: /([bcdfghjklmnprstvwz])([aiueo])([bcdgkpt])/) else {
            return nil
        }
        func sound(_ c: Substring) -> String { c == "c" ? "k" : String(c) }
        return sound(match.1) + String(match.2) + sound(match.3) + sound(match.3)
            + (match.3 == "t" || match.3 == "d" ? "o" : "u")
    }

    /// かなだけで書かれ、読みとして使える。
    package static func isReading(_ text: String) -> Bool { text.count >= 2 && text.allSatisfy(Phonetics.isKana) }

    /// 読みが分からず、聞き違いを探せない。略語は 1 字ずつの読みで探せる。
    package var needsReading: Bool { !term.isEmpty && readings.isEmpty && spelledReading == nil && !isAcronym }

    /// 保存する形。前後の空白と空の行を除き、同じ用語は最初の 1 件にまとめる（補足は先にある方を使う）。
    package static func cleaned(_ entries: [GlossaryEntry]) -> [GlossaryEntry] {
        var result: [GlossaryEntry] = []
        var indices: [String: Int] = [:]
        for entry in entries {
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            let note = entry.note.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            if let index = indices[term] {
                if result[index].note.isEmpty { result[index].note = note }
            } else {
                indices[term] = result.count
                result.append(GlossaryEntry(term: term, note: note))
            }
        }
        return result
    }
}

/// 文字起こしの中で、用語集の言葉の聞き違いかもしれない所。
package struct GlossaryCandidate: Sendable, Equatable {
    package let entry: GlossaryEntry
    /// 文字起こしに書かれている形。
    package let surface: String
    /// 文字起こし全体の中の位置。
    package let range: Range<String.Index>
    /// 読みの違いの大きさ（0 なら同じ読み）。
    package let distance: Double
}

package enum GlossaryMatcher {
    /// 読みが近い所を、文字起こしの順に返す。すでに正しい書き方の所は返さない。
    package static func candidates(_ entries: [GlossaryEntry], in text: String) -> [GlossaryCandidate] {
        let targets = entries.flatMap { entry in
            var readings = entry.readings
            // 読みの書かれていない略語は、1 字ずつの読みで探す（RFP の「アールエフピー」）。
            if readings.isEmpty, entry.isAcronym, let spelled = Phonetics.spelledOut(entry.term) {
                readings = [spelled]
            }
            return
                (readings.map(Phonetics.sounds(ofText:))
                + [entry.spelledReading].compactMap(\.self).map(Phonetics.sounds(ofLatin:)))
                .map { (entry: entry, sounds: $0) }
        }.filter { $0.sounds.count >= 3 }
        let latin = LatinTargets(entries)
        guard !targets.isEmpty || !latin.isEmpty else { return [] }
        var distances = DistanceCache(targets: targets)
        var found: [GlossaryCandidate] = []
        // 同じ言葉の読みを何度も作らない（1 時間の会議で数万語になる）。
        var known: [String: [Phonetics.Sound]] = [:]
        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            if Task.isCancelled { return [] }
            let lineEnd = text[lineStart...].firstIndex(where: \.isNewline) ?? text.endIndex
            found += scan(text, lineStart..<lineEnd, latin, &distances, &known)
            lineStart = lineEnd < text.endIndex ? text.index(after: lineEnd) : lineEnd
        }
        return found
    }

    /// 会議ごとに使い捨てる。表記や敬称は出現位置で異なるので、距離の判定だけを再利用する。
    private struct DistanceCache {
        struct Key: Hashable {
            let sounds: [Phonetics.Sound]
            let katakana: Bool
        }
        typealias Match = (GlossaryEntry, Double)
        let targets: [(entry: GlossaryEntry, sounds: [Phonetics.Sound])]
        var cache: [Key: [Match]] = [:]
        var remaining = 16_384

        mutating func matches(_ sounds: [Phonetics.Sound], katakana: Bool) -> [Match] {
            let key = Key(sounds: sounds, katakana: katakana)
            if let cached = cache[key] { return cached }
            var matches: [Match] = []
            for target in targets {
                let longest = max(sounds.count, target.sounds.count)
                let limit = Tuning.glossaryDistance(sounds: longest, katakana: katakana)
                let minimum = Double(abs(sounds.count - target.sounds.count)) * Phonetics.smallestGap
                guard minimum <= limit * Double(longest) else { continue }
                let distance = Phonetics.distance(sounds, target.sounds)
                if distance <= limit { matches.append((target.entry, distance)) }
            }
            // 異なる語や同音の登録が多くても、キーと候補の合計数を上限内に保つ。
            if sounds.count <= 128, remaining > matches.count {
                cache[key] = matches
                remaining -= 1 + matches.count
            }
            return matches
        }
    }

    /// 英字だけの表記（音声認識は「rfb」「room」のように小文字で出す）と比べる用語。
    private struct LatinTargets {
        private let terms: Set<String>
        private let aliases: [String: [GlossaryEntry]]
        private let acronyms: [(entry: GlossaryEntry, sounds: [Phonetics.Sound])]

        init(_ entries: [GlossaryEntry]) {
            terms = Set(entries.map { $0.term.lowercased() })
            var aliases: [String: [GlossaryEntry]] = [:]
            for entry in entries {
                for alias in Set(entry.aliases.map { $0.lowercased() }) { aliases[alias, default: []].append(entry) }
            }
            self.aliases = aliases
            acronyms = entries.filter(\.isAcronym).compactMap { entry in
                Phonetics.spelledOut(entry.term).map { (entry, Phonetics.sounds(ofText: $0)) }
            }
        }

        var isEmpty: Bool { aliases.isEmpty && acronyms.isEmpty }

        /// 大文字小文字だけが違うものは、議事録の側で整うので返さない。
        /// `sameSound` は、英単語としての読み（辞書にあるものだけ。「with」はウィズ）が用語と同じもの。
        func matches(_ surface: String, sameSound: () -> [GlossaryEntry]) -> [(GlossaryEntry, Double)] {
            let word = surface.lowercased()
            guard !terms.contains(word) else { return [] }
            if let entries = aliases[word] { return entries.map { ($0, 0) } }
            guard GlossaryEntry.acronymLength.contains(word.count), let spelled = Phonetics.spelledOut(word) else {
                return []
            }
            // 「mail」と「メール」のような、同じ言葉の書き方の違いは聞き違いではないので、英字の用語だけを見る。
            let same = sameSound().filter { $0.term.allSatisfy(\.isASCII) }
            if !same.isEmpty { return same.map { ($0, 0) } }
            var sounds: [Phonetics.Sound]?
            return acronyms.compactMap { target in
                guard Phonetics.mishearsLetters(word, of: target.entry.term) else { return nil }
                let heard = sounds ?? Phonetics.sounds(ofText: spelled)
                sounds = heard
                let distance = Phonetics.distance(heard, target.sounds)
                let longest = max(heard.count, target.sounds.count)
                return distance <= Tuning.glossaryDistance(sounds: longest, katakana: false)
                    ? (target.entry, distance) : nil
            }
        }
    }

    /// 「ec2」「s3-api」のような、つながった英数字の一部分。
    private static func cutsLatin(_ text: String, _ range: Range<String.Index>) -> Bool {
        func joins(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || "-_@/'".contains(c)) }
        return range.lowerBound > text.startIndex && joins(text[text.index(before: range.lowerBound)])
            || range.upperBound < text.endIndex && joins(text[range.upperBound])
    }

    private static func scan(
        _ text: String, _ line: Range<String.Index>, _ latin: LatinTargets, _ distances: inout DistanceCache,
        _ known: inout [String: [Phonetics.Sound]]
    ) -> [GlossaryCandidate] {
        // 話者名と時刻は見ない。`TranscriptLine` より緩く、全角のコロンの前も話者名とみなす（揃えると候補が変わる）。
        let body = text[line].firstMatch(of: /^\[[\d:]+\]\s*[^:：]{1,40}[:：]\s/)?.range.upperBound ?? line.lowerBound
        let words = Phonetics.words(in: text, range: body..<line.upperBound, known: &known)
        var all: [GlossaryCandidate] = []
        for index in words.indices {
            for length in 1...3 where index + length <= words.count {
                let group = words[index..<(index + length)]
                let range = words[index].range.lowerBound..<words[index + length - 1].range.upperBound
                // 間に読点などがある並びと、カタカナ語の一部分（「トップページ」の「トップ」）は、1 つの言葉とみなさない。
                guard zip(group, group.dropFirst()).allSatisfy({ $0.range.upperBound == $1.range.lowerBound }),
                    !Phonetics.cutsKatakana(text, range),
                    !text[words[index].range].allSatisfy(Phonetics.isHiragana),
                    !particles.contains(String(text[words[index + length - 1].range])),
                    !Phonetics.isInflected(text[words[index + length - 1].range])
                else { continue }
                let surface = String(text[range])
                if surface.allSatisfy(\.isASCII) {
                    // 英字の表記は人名ではないので、「pmoさん」のように敬称が続いても候補にする。
                    guard !cutsLatin(text, range) else { continue }
                    let matches = latin.matches(surface) {
                        distances.matches(group.flatMap(\.sounds), katakana: false).filter { $0.1 == 0 }.map(\.0)
                    }
                    all += matches.map {
                        GlossaryCandidate(entry: $0.0, surface: surface, range: range, distance: $0.1)
                    }
                    continue
                }
                guard surface.count >= 2, !surface.allSatisfy(Phonetics.isHiragana)
                else { continue }
                let katakana = surface.allSatisfy(Phonetics.isKatakana)
                // 「人間ドック」「問い合わせフォーム」のように、漢字の語に直に続くカタカナは、複合語の一部とみなす。
                if katakana, index > 0, words[index - 1].range.upperBound == range.lowerBound,
                    text[words[index - 1].range].contains(where: Phonetics.isKanji)
                {
                    continue
                }
                let sounds = group.flatMap(\.sounds)
                for (entry, distance) in distances.matches(sounds, katakana: katakana) {
                    guard surface.range(of: entry.term, options: .caseInsensitive) == nil,
                        entry.term.range(of: surface, options: .caseInsensitive) == nil
                    else { continue }
                    // 人名は、読みが同じとき（高橋→髙橋）だけ。似た名前の別人に書き換える方が、直さないより害が大きい。
                    // 英字の略語（「石井さん」と EC）にもしない。
                    // 英字の混ざった表記（「pm王さん」）は人名ではないので、敬称を残して候補にする。
                    if distance > 0 || entry.term.allSatisfy(\.isASCII), !surface.contains(where: Phonetics.isLatin),
                        text[range.upperBound...].prefixMatch(of: /さん|様|さま|氏|くん|君|ちゃん/) != nil
                    {
                        continue
                    }
                    all.append(
                        GlossaryCandidate(entry: entry, surface: surface, range: range, distance: distance))
                }
            }
        }
        // 近い順（同じなら長い順）に、重ならないように選ぶ。
        var chosen: [GlossaryCandidate] = []
        for candidate in all.sorted(by: {
            $0.distance != $1.distance ? $0.distance < $1.distance : $0.surface.count > $1.surface.count
        }) where !chosen.contains(where: { $0.range.overlaps(candidate.range) }) {
            chosen.append(candidate)
        }
        return chosen.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    private static let particles: Set<String> = ["は", "を", "が", "に", "で", "と", "も", "の", "へ", "や", "か", "て", "た"]
}
