import CoreFoundation
import Foundation

/// 日本語の読みの比較。読みは macOS の形態素の辞書（CFStringTokenizer）から取る。通信はしない。
enum Phonetics {
    /// 1 音（ASCII の 1 文字）。
    typealias Sound = UInt8

    struct Word {
        let range: Range<String.Index>
        let sounds: [Sound]
    }

    static func isKana(_ c: Character) -> Bool { isHiragana(c) || isKatakana(c) }
    static func isHiragana(_ c: Character) -> Bool { ("\u{3041}"..."\u{309F}").contains(c) }
    static func isKanji(_ c: Character) -> Bool { ("\u{4E00}"..."\u{9FFF}").contains(c) || c == "々" }
    static func isKatakana(_ c: Character) -> Bool { ("\u{30A1}"..."\u{30FA}").contains(c) || c == "ー" }

    static func isLatin(_ c: Character) -> Bool { c.isASCII && c.isLetter }

    /// 送りがなで終わる語（「決め」「新しい」）。用語の聞き違いはほとんど名詞の形で出るので、候補にしない。
    static func isInflected(_ word: Substring) -> Bool {
        guard let last = word.last else { return false }
        return isHiragana(last) && !word.allSatisfy(isKana)
    }

    static func cutsKatakana(_ text: String, _ range: Range<String.Index>) -> Bool {
        if range.lowerBound > text.startIndex, isKatakana(text[range.lowerBound]),
            isKatakana(text[text.index(before: range.lowerBound)])
        {
            return true
        }
        return range.upperBound < text.endIndex && isKatakana(text[range.upperBound])
            && isKatakana(text[text.index(before: range.upperBound)])
    }

    static func words(in text: String, range: Range<String.Index>, known: inout [String: [Sound]]) -> [Word] {
        let part = String(text[range]) as NSString
        let tokenizer = CFStringTokenizerCreate(
            nil, part, CFRange(location: 0, length: part.length), kCFStringTokenizerUnitWord,
            Locale(identifier: "ja_JP") as CFLocale)
        var words: [Word] = []
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let lower = text.utf16.index(range.lowerBound, offsetBy: token.location)
            let upper = text.utf16.index(lower, offsetBy: token.length)
            let word = String(text[lower..<upper])
            // 漢字の読みは前後の言葉で変わるので、覚えるのはかなの言葉だけ。
            if let sounds = known[word] {
                words.append(Word(range: lower..<upper, sounds: sounds))
            } else if let latin = kanaLatin(word) {
                let sounds = sounds(ofLatin: latin)
                known[word] = sounds
                words.append(Word(range: lower..<upper, sounds: sounds))
            } else if let latin = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String
            {
                words.append(Word(range: lower..<upper, sounds: sounds(ofLatin: latin)))
            }
        }
        return words
    }

    static func sounds(ofText text: String) -> [Sound] {
        if let latin = kanaLatin(text) { return sounds(ofLatin: latin) }
        var known: [String: [Sound]] = [:]
        return words(in: text, range: text.startIndex..<text.endIndex, known: &known).flatMap(\.sounds)
    }

    /// かなだけの言葉は、辞書で分けずにそのままローマ字にする（「ポック」のような辞書に無い語のため）。
    private static func kanaLatin(_ text: String) -> String? {
        guard !text.isEmpty, text.allSatisfy(isKana) else { return nil }
        return text.applyingTransform(.hiraganaToKatakana, reverse: false)?
            .applyingTransform(.latinToKatakana, reverse: true)
    }

    /// ローマ字を音の並びにする。長音は短くそろえ、促音は Q、拗音などの 2 字の子音は 1 音にまとめる。
    static func sounds(ofLatin latin: String) -> [Sound] {
        var s = latin.lowercased().folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        for (from, to) in [
            ("tch", "QC"), ("ssh", "QS"), ("sh", "S"), ("ch", "C"), ("ts", "T"), ("ou", "o"), ("oo", "o"), ("uu", "u"),
            ("ei", "e"), ("ee", "e"), ("aa", "a"), ("ii", "i"),
        ] {
            s = s.replacingOccurrences(of: from, with: to)
        }
        var result: [Sound] = []
        for c in s.utf8 where (65...90).contains(c) || (97...122).contains(c) {
            if c == result.last {
                // 語の境目をまたいで伸びた母音は 1 つにそろえ、重なった子音は促音にする（「ん」の n はそのまま）。
                if vowels.contains(c) { continue }
                if c != UInt8(ascii: "n") { result[result.count - 1] = geminate }
            }
            result.append(c)
        }
        return result
    }

    private static let vowels = Array("aiueo".utf8)
    private static let geminate = UInt8(ascii: "Q")

    /// 音の並びの編集距離。聞き違えやすい組は小さく数える。
    static func distance(_ a: [Sound], _ b: [Sound]) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 1 }
        var row = [0.0]
        row.reserveCapacity(b.count + 1)
        var total = 0.0
        for c in b {
            total += gap(c)
            row.append(total)
        }
        for x in a {
            var diagonal = row[0]
            row[0] += gap(x)
            for (j, y) in b.enumerated() {
                let value = min(diagonal + swaps[Int(x) << 7 | Int(y)], row[j + 1] + gap(x), row[j] + gap(y))
                diagonal = row[j + 1]
                row[j + 1] = value
            }
        }
        return row[b.count] / Double(max(a.count, b.count))
    }

    /// 英字の略語を 1 字ずつ読んだかな（「RFP」→「アールエフピー」）。英字だけの語でなければ nil。
    static func spelledOut(_ word: String) -> String? {
        let names = word.lowercased().compactMap { letterNames[$0] }
        return names.isEmpty || names.count != word.count ? nil : names.joined()
    }

    /// 聞き違えた略語かどうか。略語は 1 字違えば別の言葉（CMS と AMS、PM と PMO）なので、全体の近さだけでは決めない。
    /// 正しい側のどの字にも、名前の似た字が順に当たることを求める。1 字が 2 字に割れた形（J→gj）は認める。
    static func mishearsLetters(_ heard: String, of term: String) -> Bool {
        let heard = Array(heard.lowercased())
        // 直前の字までに、正しい側の何字目に当たっているか（あり得る位置すべて）。
        var positions: Set<Int> = []
        let term = Array(term.lowercased())
        for (index, c) in heard.enumerated() {
            let next = index == 0 ? [0] : positions.union(positions.map { $0 + 1 })
            positions = next.filter { $0 < term.count && soundsAlike(c, term[$0]) }
        }
        return positions.contains(term.count - 1)
    }

    /// 名前を聞き違えやすい字。音の距離で決めると、「エム」と「エス」や「シー」と「ピー」まで近くなるので、組で持つ。
    private static func soundsAlike(_ a: Character, _ b: Character) -> Bool {
        a == b || ["mn", "bdv", "bdpt", "gj", "fs"].contains { $0.contains(a) && $0.contains(b) }
    }

    private static let letterNames: [Character: String] = [
        "a": "エー", "b": "ビー", "c": "シー", "d": "ディー", "e": "イー", "f": "エフ", "g": "ジー", "h": "エイチ",
        "i": "アイ", "j": "ジェー", "k": "ケー", "l": "エル", "m": "エム", "n": "エヌ", "o": "オー", "p": "ピー",
        "q": "キュー", "r": "アール", "s": "エス", "t": "ティー", "u": "ユー", "v": "ブイ", "w": "ダブリュー",
        "x": "エックス", "y": "ワイ", "z": "ゼット",
    ]

    static let smallestGap = 0.5
    private static func gap(_ c: Sound) -> Double { c == geminate ? smallestGap : 1 }

    /// 音の組ごとの違いの大きさ（x << 7 | y）。
    private static let swaps: [Double] = {
        let near = ["ptk", "bdg", "kg", "td", "sz", "hbp", "Ss", "CS", "CT", "zd", "zj", "mn", "rd"].map {
            Array($0.utf8)
        }
        let stops = Array("ptkbdg".utf8)
        var table = [Double](repeating: 1, count: 128 * 128)
        for x in UInt8(0)..<128 {
            for y in UInt8(0)..<128 {
                let cost: Double =
                    if x == y {
                        0
                    } else if near.contains(where: { $0.contains(x) && $0.contains(y) }) {
                        0.5
                    } else if stops.contains(x), stops.contains(y) {
                        0.75
                    } else {
                        1
                    }
                table[Int(x) << 7 | Int(y)] = cost
            }
        }
        return table
    }()
}
