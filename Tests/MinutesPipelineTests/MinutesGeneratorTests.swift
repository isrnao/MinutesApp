import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

@Suite struct MinutesGeneratorTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test func regenerationPreservesExistingFilesAndUsesConfirmedText() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let output = OutputFolder(root: root)
        let text = "[00:03] 甲: 確定済みです。\n"
        let input = try output.saveTranscript(text, name: "meeting")
        let old = try output.saveMinutes("初稿", transcript: text, name: "meeting")
        let original = try Data(contentsOf: old)
        let writer = FakeWriter(result: .success("# 改訂"))
        let generator = MinutesGenerator(
            writer: writer, template: "{会議日}", gate: HeavyWorkGate(),
            timeZone: TimeZone(secondsFromGMT: 0)!)
        let url = try await generator.regenerate(
            transcript: input, meetingStart: Date(timeIntervalSince1970: 0), output: output
        ).file
        #expect(await writer.seen.prompt?.user == text)
        #expect(await writer.seen.prompt?.system.contains("1970-01-01") == true)
        #expect(url != old)
        #expect(try String(contentsOf: url, encoding: .utf8) == "# 改訂\n\n---\n\n## 文字起こし全文\n\n" + text)
        #expect(throws: StoreError.self) {
            try output.saveMinutes("別の内容", transcript: text, name: "meeting", replace: false)
        }
        #expect(try Data(contentsOf: old) == original)
        #expect(try String(contentsOf: input, encoding: .utf8) == text)
    }

    @Test func measurementReturnsOnlyDurations() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        struct Measured: MinutesWriting {
            func write(_ prompt: Prompt) async throws(WriterError) -> String { throw .malformedResponse }
            func writeMeasured(_ prompt: Prompt) async throws(WriterError) -> WrittenMinutes {
                var result = WrittenMinutes(text: "# 結果")
                result.serverStart = .seconds(1)
                result.firstContent = .seconds(2)
                result.remaining = .seconds(3)
                result.serverStop = .milliseconds(100)
                return result
            }
        }
        let output = OutputFolder(root: root)
        let url = try output.saveTranscript("架空の発言", name: "test")
        let generator = MinutesGenerator(writer: Measured(), template: "template", gate: HeavyWorkGate())
        let result = try await generator.regenerate(transcript: url, meetingStart: nil, output: output)
        #expect(result.seconds == ["llmServerStart": 1, "llmFirstContent": 2, "llmRemaining": 3, "llmServerStop": 0.1])
    }

    @Test func invalidInputAndFailedGenerationLeaveNoMarkdown() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let output = OutputFolder(root: root)
        let writer = FakeWriter(result: .failure(.truncated))
        let generator = MinutesGenerator(writer: writer, template: "template", gate: HeavyWorkGate())
        let empty = try output.saveTranscript("  \n", name: "empty")
        await #expect(throws: MinutesGenerator.InputError.self) {
            try await generator.regenerate(transcript: empty, meetingStart: nil, output: output)
        }
        #expect(await writer.seen.prompt == nil)
        let input = try output.saveTranscript("架空の会議", name: "input")
        await #expect(throws: WriterError.truncated) {
            try await generator.regenerate(transcript: input, meetingStart: nil, output: output)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.minutesDirectory.path).count == 2)
    }

    /// 判定の答えを返し、議事録の依頼文を覚える。
    private struct Reviewing: MinutesWriting {
        let reply: String?
        let seen = PromptBox()
        let asked = PromptBox()
        func write(_ prompt: Prompt) async throws(WriterError) -> String {
            await seen.set(prompt)
            return "# 結果"
        }
        func writeMeasured(review: Prompt, then: @Sendable (String?) -> Prompt) async throws(WriterError)
            -> WrittenMinutes
        {
            await asked.set(review)
            return try await writeMeasured(then(reply))
        }
    }

    @Test(arguments: ["1: B", "1: A", nil])
    func glossaryChangesOnlyTheTextForMinutes(reply: String?) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let output = OutputFolder(root: root)
        let text = "[00:03] 甲: 店頭のトップです。\n"
        let input = try output.saveTranscript(text, name: "meeting")
        let writer = Reviewing(reply: reply)
        var generator = MinutesGenerator(writer: writer, template: "template", gate: HeavyWorkGate())
        generator.glossary = [GlossaryEntry(term: "POP", note: "ポップ。店頭に設置する販促物")]
        let result = try await generator.regenerate(transcript: input, meetingStart: nil, output: output)
        let prompt = try #require(await writer.seen.prompt)
        let corrected = reply == "1: B"
        #expect(prompt.user == (corrected ? "[00:03] 甲: 店頭のPOPです。\n" : text))
        #expect(result.corrections.count == (corrected ? 1 : 0))
        // 用語集は議事録の依頼文に入れない。添付する全文と元のファイルは原文のまま。
        #expect(!prompt.system.contains("販促物"))
        #expect(try String(contentsOf: result.file, encoding: .utf8).hasSuffix("## 文字起こし全文\n\n" + text))
        #expect(try String(contentsOf: input, encoding: .utf8) == text)
    }

    @Test(arguments: [true, false])
    func overlapKeepsReviewBeforeGeneration(allowed: Bool) async throws {
        struct Writer: PreparingMinutesWriter {
            let expected: Bool
            func write(_ prompt: Prompt) async throws(WriterError) -> String {
                if prompt.user.contains("1.") { return "1: B" }
                return prompt.user
            }
            func writeMeasured(
                preparing: @escaping @Sendable () -> Prompt?,
                then: @Sendable (String?) -> Prompt
            ) async throws(WriterError) -> WrittenMinutes {
                #expect(expected)
                #expect(preparing() != nil)
                var result = WrittenMinutes(text: then("1: B").user)
                result.glossaryOverlap = .milliseconds(1)
                return result
            }
        }
        var generator = MinutesGenerator(
            writer: Writer(expected: allowed), template: "test",
            gate: HeavyWorkGate(), allowsOverlap: { allowed })
        generator.glossary = [GlossaryEntry(term: "POP", note: "ポップ")]
        let result = try await generator.generateReviewed(
            transcript: "[00:03] 甲: 店頭のトップです。", meetingStart: nil)
        #expect(result.minutes.text == "[00:03] 甲: 店頭のPOPです。")
        #expect(result.corrections.count == 1)
        #expect((result.minutes.glossaryOverlap != nil) == allowed)
        #expect(result.minutes.glossarySearch != nil)
    }

    @Test func emptyGlossaryAsksNothing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let output = OutputFolder(root: root)
        let input = try output.saveTranscript("[00:03] 甲: 店頭のトップです。\n", name: "meeting")
        let writer = Reviewing(reply: "1: B")
        let generator = MinutesGenerator(writer: writer, template: "template", gate: HeavyWorkGate())
        _ = try await generator.regenerate(transcript: input, meetingStart: nil, output: output)
        #expect(await writer.asked.prompt == nil)
        #expect(await writer.seen.prompt == Prompt(system: "template", user: "[00:03] 甲: 店頭のトップです。\n"))
    }

    @Test func datesUseMeetingTimeAndPreserveTranscript() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let output = OutputFolder(root: root)
        let input = "初稿は来週の金曜までに。"
        let url = try output.saveTranscript(input, name: "meeting")
        let writer = FakeWriter(result: .success("# 会議\n初稿は来週金曜【D01】まで。"))
        let zone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let meeting = try #require(ISO8601DateFormatter().date(from: "2026-12-06T15:01:00Z"))
        let generator = MinutesGenerator(
            writer: writer, template: "{会議日}", gate: HeavyWorkGate(), timeZone: zone)
        let direct = try await generator.generateReviewed(transcript: input, meetingStart: meeting).minutes
        #expect(direct.text == "# 会議\n初稿は来週金曜（2026-12-18）まで。")
        let file = try await generator.regenerate(transcript: url, meetingStart: meeting, output: output).file
        let prompt = try #require(await writer.seen.prompt)
        #expect(prompt.user == "初稿は来週の金曜【D01】までに。")
        #expect(!PromptContext.augment(prompt).system.contains("早見表"))
        #expect(
            try String(contentsOf: file, encoding: .utf8) == direct.text + "\n\n---\n\n## 文字起こし全文\n\n" + input)
        #expect(try String(contentsOf: url, encoding: .utf8) == input)
    }

    /// 会議日が分からない取り込みで、利用者のテンプレートに日付が書いてあるときだけ、早見表を付ける。
    /// 会議日が分かれば、日付はアプリが確定するので付けない。
    @Test(
        arguments: [
            ("Date: 2026-12-31\n議事録を書く。", nil, "日付の早見表（会議日 2026-12-31 は木曜日。"),
            ("Date: {会議日}\n議事録を書く。", nil, nil), ("議事録を書く。", nil, nil),
            ("Date: 2026-12-31\n議事録を書く。", Date(timeIntervalSince1970: 0), nil),
        ] as [(String, Date?, String?)])
    func dateTableOnlyForDatedTemplates(template: String, meetingStart: Date?, table: String?) async throws {
        let writer = FakeWriter(result: .success("# 会議"))
        let generator = MinutesGenerator(writer: writer, template: template, gate: HeavyWorkGate())
        _ = try await generator.generateReviewed(transcript: "[00:03] 甲: 来週金曜まで。", meetingStart: meetingStart)
        let prompt = try #require(await writer.seen.prompt)
        // 早見表は、サーバーへ送る直前に付ける。
        let sent = PromptContext.augment(prompt)
        #expect(sent.user == prompt.user)
        #expect(sent.system.hasSuffix(prompt.system))
        if let table {
            #expect(prompt.system == template)
            #expect(sent.system.hasPrefix(table))
            #expect(sent.system.contains("来週金曜=2027-01-08"))
        } else {
            #expect(sent == prompt)
        }
    }

    @Test func dateTagsAreAddedAfterGlossaryReview() async throws {
        let writer = Reviewing(reply: "1: B")
        var generator = MinutesGenerator(writer: writer, template: "template", gate: HeavyWorkGate())
        generator.glossary = [GlossaryEntry(term: "POP", note: "ポップ。店頭に設置する販促物")]
        let result = try await generator.generateReviewed(
            transcript: "[00:03] 甲: 店頭のトップは来週金曜まで。", meetingStart: Date(timeIntervalSince1970: 0))
        #expect(result.corrections.count == 1)
        #expect(await writer.asked.prompt?.user.contains("【D") == false)
        #expect(await writer.seen.prompt?.user.contains("POPは来週金曜【D01】") == true)
    }

    @Test func participantsAndTitleAreWrittenByTheApp() async throws {
        let body = "\n\n## 参加者\n- 木村\n- 話者1\n- 小川\n\n## 決定事項\n- 初稿は来週金曜【D01】まで\n"
        let writer = FakeWriter(result: .success("# 議事録 - 課題の確認" + body))
        let generator = MinutesGenerator(
            writer: writer, template: "template", gate: HeavyWorkGate(), timeZone: TimeZone(secondsFromGMT: 0)!)
        let transcript = "[00:03] 木村: 初稿は来週の金曜までに。小川さんにも伝えます。\n[00:09] 石井: はい。\n"
        let start = Date(timeIntervalSince1970: 0)
        let expected = "\n\n## 参加者\n- 木村\n- 石井\n\n## 決定事項\n- 初稿は来週金曜（1970-01-09）まで\n"
        // 会議名の中の日付の言い方には、日付を添えない。末尾には、日付の後処理が確認事項を足すことがある。
        let titled = try await generator.generateReviewed(
            transcript: transcript, meetingStart: start, title: "会議への参加 | 来週金曜の公開判定")
        #expect(titled.minutes.text.hasPrefix("# 議事録 - 来週金曜の公開判定" + expected))
        for title in ["Microsoft Teams Call", nil] {
            let result = try await generator.generateReviewed(
                transcript: transcript, meetingStart: start, title: title)
            #expect(result.minutes.text.hasPrefix("# 議事録 - 課題の確認" + expected))
        }
    }

    /// 参加者は、用語を直す前の話者ラベルから取る。
    @Test func participantsUseLabelsBeforeGlossary() async throws {
        struct Writer: MinutesWriting {
            func write(_ prompt: Prompt) async throws(WriterError) -> String {
                prompt.user.hasPrefix("[") ? "## 参加者\n- 誰か" : "1: B"
            }
        }
        var generator = MinutesGenerator(writer: Writer(), template: "template", gate: HeavyWorkGate())
        generator.glossary = [GlossaryEntry(term: "POP", note: "ポップ")]
        let result = try await generator.generateReviewed(
            transcript: "[00:03] トップ: 店頭のトップです。", meetingStart: nil)
        #expect(result.minutes.text == "## 参加者\n- トップ")
    }
}
