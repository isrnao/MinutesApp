import Foundation

/// 候補が聞き違いかどうかを LLM に聞く依頼文と、その答えの当てはめ。
///
/// 議事録の依頼文には用語集を入れない（入れても Gemma 4 E4B は直さず、置く場所によっては用語集を書き写した）。
/// 文字起こしの方を直してから、今までと同じ依頼文で議事録を作る。
package struct GlossaryReview: Sendable {
    package struct Correction: Sendable, Equatable {
        package let surface: String
        package let term: String
        package var count: Int
    }

    private let text: String
    /// 同じ語が続かない順に並べた候補（続くと、前の答えに引きずられる）。
    private let ordered: [GlossaryCandidate]

    /// 候補が無ければ nil（LLM に聞かない）。
    package init?(entries: [GlossaryEntry], transcript: String) {
        let candidates = GlossaryMatcher.candidates(entries, in: transcript)
        guard !candidates.isEmpty else { return nil }
        text = transcript
        var seen: [String: Int] = [:]
        let ranked = candidates.enumerated().map { index, candidate in
            let turn = seen[Self.key(candidate), default: 0]
            seen[Self.key(candidate)] = turn + 1
            return (turn: turn, index: index, candidate: candidate)
        }
        ordered = ranked.sorted { ($0.turn, $0.index) < ($1.turn, $1.index) }.map(\.candidate)
    }

    package var prompt: Prompt {
        let system = """
            あなたは会議の文字起こしの校正者です。音声認識は、言葉を音の近い別の言葉に書き間違えることがあります。
            番号ごとに、同じ発言の書き起こしを2通り示します。話の流れから、実際の発言として自然なほうを選んでください。どちらとも言えないときは A を選んでください。

            出力は、番号ごとに1行で「番号: A」か「番号: B」だけを書いてください。説明は書かないでください。

            """
        let items = ordered.prefix(Tuning.glossaryReviewLimit).enumerated().map { index, candidate in
            let before = Self.flatten(text[..<candidate.range.lowerBound].suffix(Tuning.glossaryContext))
            let after = Self.flatten(text[candidate.range.upperBound...].prefix(Tuning.glossaryContext))
            let note = candidate.entry.note.isEmpty ? "" : ": " + candidate.entry.note
            return """
                \(index + 1).
                A: …\(before)【\(candidate.surface)】\(after)…
                B: …\(before)【\(candidate.entry.term)】\(after)…
                （\(candidate.entry.term)\(note)）
                """
        }
        return Prompt(system: system, user: items.joined(separator: "\n"))
    }

    /// 答えを当てはめる。読めない答えや、答えの無い番号は直さない。
    package func apply(_ reply: String) -> (text: String, corrections: [Correction]) {
        var answers: [Int: Bool] = [:]
        for line in reply.split(whereSeparator: \.isNewline) {
            guard let match = line.firstMatch(of: /^\s*(\d+)\s*[:：.]\s*([AB])\b/), let number = Int(match.1),
                (1...ordered.count).contains(number), answers[number - 1] == nil
            else { continue }
            answers[number - 1] = match.2 == "B"
        }
        var votes: [String: Set<Bool>] = [:]
        for (index, candidate) in ordered.prefix(Tuning.glossaryReviewLimit).enumerated() {
            votes[Self.key(candidate), default: []].insert(answers[index] ?? false)
        }
        let accepted = ordered.enumerated().filter { index, candidate in
            index < Tuning.glossaryReviewLimit ? answers[index] ?? false : votes[Self.key(candidate)] == [true]
        }.map(\.element).sorted { $0.range.lowerBound < $1.range.lowerBound }

        var output = ""
        var position = text.startIndex
        var corrections: [Correction] = []
        for candidate in accepted {
            output += text[position..<candidate.range.lowerBound] + candidate.entry.term
            position = candidate.range.upperBound
            if let index = corrections.firstIndex(where: {
                $0.surface == candidate.surface && $0.term == candidate.entry.term
            }) {
                corrections[index].count += 1
            } else {
                corrections.append(Correction(surface: candidate.surface, term: candidate.entry.term, count: 1))
            }
        }
        return (output + text[position...], corrections)
    }

    private static func key(_ candidate: GlossaryCandidate) -> String {
        candidate.surface + "\n" + candidate.entry.term
    }

    /// 行の区切り（時刻と話者名）を「／」にして、1 行にする。
    /// 行の途中から切った文も読むので、行頭から読む `TranscriptLine` は使わない。
    private static func flatten(_ text: Substring) -> String {
        let body = text.trimmingPrefix(#/\[[\d:]+\] [^:\n]+: /#)
        return String(
            body.replacing(#/\s*\n\[[\d:]+\] [^:\n]+: /#, with: " ／ ").replacing("\n", with: " "))
    }
}
