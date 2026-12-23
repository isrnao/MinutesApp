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
