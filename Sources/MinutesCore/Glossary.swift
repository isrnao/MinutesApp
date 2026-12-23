import Foundation

/// 用語集の 1 件。誤認の形は登録しない（読みの近さで探し、文脈の判定は LLM に任せる）。
public struct GlossaryEntry: Sendable, Equatable, Codable {
    /// 正式な書き方。
    public var term: String
    /// 読み・意味・所属など。「ポップ。店頭に設置する販促物」のように、かなの読みを先頭に書くと読みとして使う
    /// （言い方が複数あれば「ピーオーシー、ポック。概念実証」のように「、」で並べる）。
    public var note: String

    public init(term: String, note: String = "") {
        self.term = term
        self.note = note
    }

    private enum CodingKeys: String, CodingKey { case term, note }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        term = try container.decode(String.self, forKey: .term)
        note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
    }

    /// 補足の先頭（最初の「。」まで）に並ぶ、かなの読み。無ければ、日本語の用語はその言葉から推定する。
    /// 英字だけの用語は、つづりから言い方が決まらない（PoC は「ピーオーシー」とも「ポック」とも言う）ので推定しない。
    var readings: [String] {
        let head = note.prefix { $0 != "。" && !$0.isNewline }.trimmingPrefix(/(読み方?|よみ)\s*(は|[:：])\s*/)
        let written = head.split(whereSeparator: { "、,，/／・ 　".contains($0) })
            .map(String.init).prefix(while: Self.isReading)
        if !written.isEmpty { return Array(written) }
        return term.contains(where: { Phonetics.isKana($0) || Phonetics.isKanji($0) }) ? [term] : []
    }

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

    /// 読みが分からず、聞き違いを探せない。
    public var needsReading: Bool { !term.isEmpty && readings.isEmpty && spelledReading == nil }

    /// 保存する形。前後の空白と空の行を除き、同じ用語は最初の 1 件にまとめる（補足は先にある方を使う）。
    public static func cleaned(_ entries: [GlossaryEntry]) -> [GlossaryEntry] {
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
public struct GlossaryCandidate: Sendable, Equatable {
    public let entry: GlossaryEntry
    /// 文字起こしに書かれている形。
    public let surface: String
    /// 文字起こし全体の中の位置。
    public let range: Range<String.Index>
    /// 読みの違いの大きさ（0 なら同じ読み）。
    public let distance: Double
}

public enum GlossaryMatcher {
    /// 読みが近い所を、文字起こしの順に返す。すでに正しい書き方の所は返さない。
    public static func candidates(_ entries: [GlossaryEntry], in text: String) -> [GlossaryCandidate] {
        let targets = entries.flatMap { entry in
            (entry.readings.map(Phonetics.sounds(ofText:))
                + [entry.spelledReading].compactMap(\.self).map(Phonetics.sounds(ofLatin:)))
                .map { (entry: entry, sounds: $0) }
        }.filter { $0.sounds.count >= 3 }
        guard !targets.isEmpty else { return [] }
        var distances = DistanceCache(targets: targets)
        var found: [GlossaryCandidate] = []
        // 同じ言葉の読みを何度も作らない（1 時間の会議で数万語になる）。
        var known: [String: [Phonetics.Sound]] = [:]
        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            if Task.isCancelled { return [] }
            let lineEnd = text[lineStart...].firstIndex(where: \.isNewline) ?? text.endIndex
            found += scan(text, lineStart..<lineEnd, &distances, &known)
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

    private static func scan(
        _ text: String, _ line: Range<String.Index>, _ distances: inout DistanceCache,
        _ known: inout [String: [Phonetics.Sound]]
    ) -> [GlossaryCandidate] {
        // 話者名と時刻は見ない。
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
                guard surface.count >= 2, !surface.allSatisfy(\.isASCII), !surface.allSatisfy(Phonetics.isHiragana)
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
                    guard !surface.contains(entry.term), !entry.term.contains(surface) else { continue }
                    // 人名は、読みが同じとき（高橋→髙橋）だけ。似た名前の別人に書き換える方が、直さないより害が大きい。
                    // 英字の略語（「石井さん」と EC）にもしない。
                    if distance > 0 || entry.term.allSatisfy(\.isASCII),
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
