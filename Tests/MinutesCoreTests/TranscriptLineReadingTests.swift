import Foundation
import Testing

@testable import MinutesCore

/// `[MM:SS] 話者: 本文` の読み方は、使う所ごとに少しずつ違う。同じ行をどう読むかを並べて、その差を固定する。
@Suite struct TranscriptLineReadingTests {
    /// 参加者欄と、話者なしの注意書きから見た行。
    enum Head: Equatable {
        case notALine, unlabeled
        case labeled(String)
    }

    struct Row: Sendable, CustomTestStringConvertible {
        let line: String
        /// 録音の位置へ移る時刻（`TranscriptTimestamp`）。
        let seconds: Int?
        let head: Head
        /// 「期限の発言」に添える時刻（`MinutesCoverage`）。
        let time: String
        /// 用語の候補になった「佐藤」の数（`GlossaryMatcher`）。1 なら本文だけ、2 なら話者名も見ている。
        let candidates: Int
        /// 判定の依頼文で、前の行と、本文の「佐藤」との間に入る文（`GlossaryReview`）。
        let context: String
        var testDescription: String { line }

        init(
            _ line: String, _ seconds: Int?, _ head: Head, time: String, candidates: Int, context: String
        ) {
            self.line = line
            self.seconds = seconds
            self.head = head
            self.time = time
            self.candidates = candidates
            self.context = context
        }
    }

    private static let body = "来週中に佐藤へ渡します。"
    private static let labeled = Head.labeled("佐藤")
    private static let entries = [GlossaryEntry(term: "砂糖", note: "さとう。調味料")]

    // MARK: 観測する所

    private func seconds(_ text: String) -> [Int] { TranscriptTimestamp.all(in: text).map(\.seconds) }

    /// 参加者欄（`MinutesFacts`）と注意書き（`PromptContext`）は、同じ読み方をする。
    private func head(_ line: String) throws -> Head {
        func isNoted(after count: Int) -> Bool {
            let text = String(repeating: "[00:00] はい\n", count: count) + line
            return PromptContext.augment(Prompt(system: "", user: text)).system != ""
        }
        let labels = MinutesFacts.speakerLabels(in: line)
        switch (isNoted(after: 4), isNoted(after: 5)) {
        case (true, true):
            #expect(labels.isEmpty)
            return .unlabeled
        case (false, true):
            #expect(labels.isEmpty)
            return .notALine
        default:
            #expect(labels.count == 1)
            return .labeled(try #require(labels.first))
        }
    }

    private func time(_ text: String) throws -> String {
        let minutes = RelativeDateResolver(transcript: text, day: "2026-12-08").complete("## タスク\n")
        return String(try #require(minutes.firstMatch(of: /期限の発言(.*)「来週中」/)).1)
    }

    private func candidates(_ text: String) -> Int { GlossaryMatcher.candidates(Self.entries, in: text).count }

    /// 最後の候補の前に付く文。
    private func context(_ text: String) throws -> String {
        let prompt = try #require(GlossaryReview(entries: Self.entries, transcript: text)).prompt.user
        let last = try #require(prompt.components(separatedBy: "A: …").last)
        return String(last.prefix { $0 != "【" })
    }

    // MARK: 行ごとの読み方

    @Test(arguments: [
        Row("[00:05] 佐藤: \(body)", 5, labeled, time: " [00:05]", candidates: 1, context: " ／ 来週中に"),
        Row("[1:02:03] 佐藤: \(body)", 3723, labeled, time: " [1:02:03]", candidates: 1, context: " ／ 来週中に"),
        Row("[99:59:59] 佐藤: \(body)", 359_999, labeled, time: " [99:59:59]", candidates: 1, context: " ／ 来週中に"),
        // アプリが書かない形の時刻。録音の位置へは移らない。
        Row("[100:00:00] 佐藤: \(body)", nil, labeled, time: " [100:00:00]", candidates: 1, context: " ／ 来週中に"),
        Row("[01:02:03] 佐藤: \(body)", nil, labeled, time: " [01:02:03]", candidates: 1, context: " ／ 来週中に"),
        Row("[5:07] 佐藤: \(body)", nil, labeled, time: " [5:07]", candidates: 1, context: " ／ 来週中に"),
        Row("[12:60] 佐藤: \(body)", nil, labeled, time: " [12:60]", candidates: 1, context: " ／ 来週中に"),
        Row("[1:2:3:4] 佐藤: \(body)", nil, .notALine, time: "", candidates: 1, context: " ／ 来週中に"),
        Row("[00：05] 佐藤: \(body)", nil, .notALine, time: "", candidates: 2, context: " [00：05] 佐藤: 来週中に"),
        // 時刻の前後の空白。
        Row("[00:05]  佐藤: \(body)", 5, labeled, time: " [00:05]", candidates: 1, context: " ／ 来週中に"),
        Row("[00:05]佐藤: \(body)", nil, labeled, time: " [00:05]", candidates: 1, context: " [00:05]佐藤: 来週中に"),
        Row(" [00:05] 佐藤: \(body)", nil, .notALine, time: "", candidates: 2, context: "  [00:05] 佐藤: 来週中に"),
    ])
    func timestamps(_ row: Row) throws { try check(row) }

    @Test(arguments: [
        Row("[00:05] \(body)", 5, .unlabeled, time: " [00:05]", candidates: 1, context: " [00:05] 来週中に"),
        Row("[00:05] 佐藤 花子: \(body)", 5, .labeled("佐藤 花子"), time: " [00:05]", candidates: 1, context: " ／ 来週中に"),
        // 全角のコロン。
        Row("[00:05] 佐藤：\(body)", 5, .unlabeled, time: " [00:05]", candidates: 2, context: " [00:05] 佐藤：来週中に"),
        Row("[00:05] 佐藤： \(body)", 5, .unlabeled, time: " [00:05]", candidates: 1, context: " [00:05] 佐藤： 来週中に"),
        // コロンの入った話者名。
        Row("[00:05] A:佐藤: \(body)", 5, .unlabeled, time: " [00:05]", candidates: 2, context: " [00:05] A:佐藤: 来週中に"),
        Row("[00:05] 営業：佐藤: \(body)", 5, .unlabeled, time: " [00:05]", candidates: 2, context: " ／ 来週中に"),
        // 話者名と本文の区切りに見えるもの。
        Row(
            "[00:05] 佐藤の予定は次のとおり: \(body)", 5, .labeled("佐藤の予定は次のとおり"), time: " [00:05]", candidates: 1,
            context: " ／ 来週中に"),
        Row(
            "[00:05] 佐藤: 予定: \(body)", 5, labeled, time: " [00:05]", candidates: 1, context: " ／ 予定: 来週中に"),
        Row(
            "[00:05] https://a.invalid/ \(body)", 5, .unlabeled, time: " [00:05]", candidates: 1,
            context: " [00:05] https://a.invalid/ 来週中に"),
        Row(
            "[00:05] 佐藤: https://a.invalid/ \(body)", 5, labeled, time: " [00:05]", candidates: 1,
            context: " ／ https://a.invalid/ 来週中に"),
        Row(
            "[00:05] 10:30に集合。\(body)", 5, .unlabeled, time: " [00:05]", candidates: 1,
            context: " [00:05] 10:30に集合。来週中に"),
        Row(
            "[00:05] 佐藤: 10:30に集合。\(body)", 5, labeled, time: " [00:05]", candidates: 1,
            context: " ／ 10:30に集合。来週中に"),
        // 時刻の無い注記。
        Row("※ 相手側だけ。\(body)", nil, .notALine, time: "", candidates: 1, context: " ※ 相手側だけ。来週中に"),
        Row("※ 佐藤: \(body)", nil, .notALine, time: "", candidates: 2, context: " ※ 佐藤: 来週中に"),
    ])
    func labels(_ row: Row) throws { try check(row) }

    private func check(_ row: Row) throws {
        #expect(seconds(row.line) == [row.seconds].compactMap(\.self))
        #expect(try head(row.line) == row.head)
        #expect(try time(row.line) == row.time)
        #expect(candidates(row.line) == row.candidates)
        let before = try context("[00:00] 甲: 了解\n" + row.line)
        #expect(before.components(separatedBy: "了解").last == row.context)
    }

    /// 話者名とみなす長さの上限も違う。
    @Test(arguments: [(40, true, 1), (41, true, 2), (42, false, 2)])
    func longNames(length: Int, isLabel: Bool, count: Int) throws {
        let name = "佐藤 " + String(repeating: "A", count: length - 3)
        let line = "[00:05] \(name): \(Self.body)"
        #expect(seconds(line) == [5])
        #expect(try head(line) == (isLabel ? .labeled(name) : .unlabeled))
        #expect(try time(line) == " [00:05]")
        #expect(candidates(line) == count)
        // 用語の判定は、前の文を短く切ってから行頭を探すので、長い話者名は途中から残る。
        #expect(try context("[00:05] \(name): 佐藤です") == "[00:05] \(name): ".suffix(Tuning.glossaryContext))
    }

    @Test(
        arguments: [
            ("[00:05] 佐藤: ", 5, labeled, 0), ("[00:05] 佐藤:", 5, .unlabeled, 1), ("[00:05] ", 5, .unlabeled, 0),
            ("[00:05]", nil, .unlabeled, 0), ("", nil, .notALine, 0),
        ] as [(String, Int?, Head, Int)])
    func emptyBodies(line: String, seconds: Int?, head: Head, count: Int) throws {
        #expect(self.seconds(line) == [seconds].compactMap(\.self))
        #expect(try self.head(line) == head)
        #expect(candidates(line) == count)
    }

    // MARK: 行の区切り

    /// アプリは LF で書く。CRLF は、ほかで編集した文字起こしを読み直すとき。
    @Test(arguments: [("\n", " [00:05]", " ／ "), ("\r\n", "", "\r\n\r\n[00:09] 乙: ")])
    func lineBreaks(newline: String, time: String, context: String) throws {
        let text = ["※ 相手側だけ。", "", "[00:05] 佐藤: \(Self.body)", "", "[00:09] 乙: 佐藤です。", ""]
            .joined(separator: newline)
        #expect(seconds(text) == [5, 9])
        #expect(MinutesFacts.speakerLabels(in: text) == ["佐藤", "乙"])
        #expect(try self.time(text) == time)
        #expect(candidates(text) == 2)
        #expect(try self.context(text).hasSuffix("渡します。" + context))
        let unlabeled = Array(repeating: "[00:05] はい", count: 5).joined(separator: newline)
        #expect(PromptContext.augment(Prompt(system: "", user: unlabeled)).system != "")
    }
}
