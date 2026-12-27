import Foundation

extension GlossaryEntry {
    /// 音声認識に渡す語彙のヒント（正式な書き方だけ。登録の順）。
    /// 認識器は 1 行を 1 語とし、行の中の「=」から後ろを読みとみなすので、改行・制御文字・「=」を含む語は渡さない。
    /// 1 文字の語は、関係の無い所に当たりやすいので渡さない。
    package static func transcriptionHints(_ entries: [GlossaryEntry]) -> [String] {
        var seen: Set<String> = []
        let terms = entries.map { $0.term.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { term in
            term.count >= 2 && !term.contains("=") && !term.contains(where: \.isNewline)
                && !term.unicodeScalars.contains { $0.properties.generalCategory == .control }
                && seen.insert(term).inserted
        }
        return Array(terms.prefix(Tuning.transcriptionHintLimit))
    }
}

/// ヒントを付けた認識は時刻を返さない。時刻の付いた認識を土台にし、用語に当たる所の文字だけを写す。
/// 用語と離れた所の違い（ヒントの副作用で消えた語など）は採らない。
/// 敬称の付いた漢字・かなの用語（人名）への書き換えも採らない。用語集の「高橋」が「高梨さん」を「高橋さん」に変える
/// ような、似た名前の別人への書き換えは、直さないより害が大きい。英字の用語（「PMOさん」）は人名ではないので採る。
package enum TranscriptionHints {
    /// - Parameters:
    ///   - words: ヒントなしの認識の、時刻の付いた単語。
    ///   - hinted: 同じ音声の、ヒントを付けた認識の全文。
    /// - Returns: 件数と時刻は `words` と同じ。置き換えた文字は最初の単語に持たせ、残りの単語の文字は空にする。
    package static func apply(_ terms: [String], from hinted: String, to words: [WordTiming]) -> [WordTiming] {
        let pieces = words.map { Array($0.word) }
        let base = pieces.flatMap(\.self)
        let target = Array(hinted)
        let places = occurrences(of: terms, in: target)
        guard !base.isEmpty, !places.isEmpty, base != target else { return words }

        var output = base.map(String.init)
        var copiedEnd: Int?
        for change in changes(from: base, to: target) {
            guard places.contains(where: { touches(change.new, $0) }) else {
                // 「反則ものの定例」→「販促物の定例」は、「反則も」と、後ろの「の」1 つの違いに分かれる。写した直後の
                // 同じ字の重なりは、写した所の続きとみなして消す（「販促物のの定例」にしない）。
                let start = change.old.lowerBound - change.old.count
                if change.new.isEmpty, start == copiedEnd,
                    base[start..<change.old.lowerBound].elementsEqual(base[change.old])
                {
                    for index in change.old { output[index] = "" }
                }
                continue
            }
            copiedEnd = change.old.upperBound
            let text = String(target[change.new])
            if let first = change.old.first {
                for index in change.old { output[index] = "" }
                output[first] = text
            } else if change.old.lowerBound > 0 {
                output[change.old.lowerBound - 1] += text
            } else {
                output[0] = text + output[0]
            }
        }
        var result = words
        var cursor = 0
        for (index, piece) in pieces.enumerated() {
            result[index].word = output[cursor..<(cursor + piece.count)].joined()
            cursor += piece.count
        }
        return result
    }

    /// 文字が消えただけの違い（空の範囲）は、用語の途中にあるときだけ当たりとする。
    private static func touches(_ change: Range<Int>, _ term: Range<Int>) -> Bool {
        change.isEmpty
            ? term.lowerBound < change.lowerBound && change.lowerBound < term.upperBound
            : change.overlaps(term)
    }

    private static let honorifics = ["さん", "様", "さま", "氏", "くん", "君", "ちゃん"].map(Array.init)

    private static func occurrences(of terms: [String], in text: [Character]) -> [Range<Int>] {
        terms.flatMap { term -> [Range<Int>] in
            let needle = Array(term)
            guard !needle.isEmpty, needle.count <= text.count else { return [] }
            let name = !term.allSatisfy(\.isASCII)
            return (0...(text.count - needle.count)).compactMap { start in
                let range = start..<(start + needle.count)
                guard text[range].elementsEqual(needle) else { return nil }
                if name, honorifics.contains(where: { text[range.upperBound...].starts(with: $0) }) { return nil }
                return range
            }
        }
    }

    /// 2 つの文の違い（最長共通部分列）。区間は最長 30 秒で数百文字なので、表をそのまま作る。
    /// 同じ長さの並べ方が複数あれば、土台の前の方の文字に合わせる。「体験版廃のご案内資料の」と「体験版配布の」で、
    /// 「廃→配布」と「ご案内資料の」の消失を別の違いに分け、後ろを採らないため。
    private static func changes(from old: [Character], to new: [Character]) -> [(old: Range<Int>, new: Range<Int>)] {
        let width = new.count + 1
        var common = [Int32](repeating: 0, count: (old.count + 1) * width)
        for i in old.indices.reversed() {
            for j in new.indices.reversed() {
                common[i * width + j] =
                    old[i] == new[j]
                    ? common[(i + 1) * width + j + 1] + 1
                    : max(common[(i + 1) * width + j], common[i * width + j + 1])
            }
        }
        var result: [(old: Range<Int>, new: Range<Int>)] = []
        var (i, j) = (0, 0)
        var start = (old: 0, new: 0)
        func flush() {
            if start.old < i || start.new < j { result.append((start.old..<i, start.new..<j)) }
        }
        while i < old.count, j < new.count {
            if old[i] == new[j] {
                flush()
                i += 1
                j += 1
                start = (i, j)
            } else if common[i * width + j + 1] >= common[(i + 1) * width + j] {
                j += 1
            } else {
                i += 1
            }
        }
        (i, j) = (old.count, new.count)
        flush()
        return result
    }
}
