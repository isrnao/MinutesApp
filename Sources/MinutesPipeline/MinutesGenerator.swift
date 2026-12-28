import Foundation
import MinutesCore
import os

/// 通常の仕上げと、確定済みのテキストからの再生成で同じプロンプトとモデルの排他制御を使う。
package struct MinutesGenerator: Sendable {
    package let writer: any MinutesWriting
    package let template: String
    package let gate: HeavyWorkGate
    let language: String
    let timeZone: TimeZone
    /// @concurrent の理由は `PipelineDependencies.underMemoryPressure` と同じ。
    let allowsOverlap: @concurrent @Sendable () async -> Bool
    /// 用語集。空なら、依頼文も LLM の呼び出しも今までと同じ。
    package var glossary: [GlossaryEntry] = []

    package init(
        writer: any MinutesWriting, template: String, gate: HeavyWorkGate,
        language: String = "Japanese", timeZone: TimeZone = .autoupdatingCurrent,
        allowsOverlap: @escaping @concurrent @Sendable () async -> Bool = { true }
    ) {
        self.writer = writer
        self.template = template
        self.gate = gate
        self.language = language
        self.timeZone = timeZone
        self.allowsOverlap = allowsOverlap
    }

    /// 用語集があれば、聞き違いの候補を LLM に確かめ、直した文字起こしから議事録を作る。渡された文字起こしは変えない。
    /// - Parameter title: 録音や取り込みの題名。具体的な会議名なら、見出しに使う。
    func generateReviewed(transcript: String, meetingStart: Date?, title: String? = nil) async throws
        -> (minutes: WrittenMinutes, corrections: [GlossaryReview.Correction])
    {
        let dates = OSAllocatedUnfairLock(initialState: RelativeDateResolver?.none)
        let day = meetingStart.map { PromptBuilder.meetingTime(for: $0, timeZone: timeZone).date }
        let build: @Sendable (String) -> Prompt = { [template, language, timeZone] text in
            let resolver = RelativeDateResolver(transcript: text, day: day)
            dates.withLock { $0 = resolver }
            let prompt = PromptBuilder.build(
                template: template, language: language, meetingStart: meetingStart, transcript: text, timeZone: timeZone
            )
            return resolver.prepare(prompt)
        }
        let search = OSAllocatedUnfairLock(initialState: (review: GlossaryReview?.none, duration: Duration.zero))
        let prepare: @Sendable () -> Prompt? = {
            let start = ContinuousClock.now
            let review = GlossaryReview(entries: glossary, transcript: transcript)
            let prompt = review?.prompt
            search.withLock { $0 = (review, ContinuousClock.now - start) }
            return prompt
        }
        let corrections = OSAllocatedUnfairLock(initialState: [GlossaryReview.Correction]())
        let apply: @Sendable (String?) -> Prompt = { reply in
            guard let reply, let review = search.withLock({ $0.review }) else { return build(transcript) }
            let applied = review.apply(reply)
            corrections.withLock { $0 = applied.corrections }
            return build(applied.text)
        }
        var result = try await gate.withPermit(.minutesGeneration) {
            guard !glossary.isEmpty else { return try await writer.writeMeasured(build(transcript)) }
            if let concurrent = writer as? any PreparingMinutesWriter, await allowsOverlap() {
                return try await concurrent.writeMeasured(preparing: prepare, then: apply)
            }
            let prompt = prepare()
            try Task.checkCancellation()
            guard let prompt else { return try await writer.writeMeasured(build(transcript)) }
            return try await writer.writeMeasured(review: prompt, then: apply)
        }
        if !glossary.isEmpty { result.glossarySearch = search.withLock { $0.duration } }
        if let resolver = dates.withLock({ $0 }) {
            result.text = resolver.complete(result.text)
        }
        // 会議名の中の語（「12月定例」など）に日付が添えられないよう、日付の確定より後に行う。
        result.text = MinutesFacts.replacingParticipants(in: result.text, transcript: transcript)
        result.text = MinutesFacts.replacingTitle(in: result.text, with: title)
        result.text = MinutesFacts.fillingTitle(in: result.text)
        guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WriterError.emptyResponse
        }
        return (result, corrections.withLock { $0 })
    }

    package enum InputError: Error { case invalidTranscript }

    /// 音声や話者記録を読まない。用語集があれば使う。既存のファイルは変更しない。
    @concurrent package func regenerate(transcript url: URL, meetingStart: Date?, output: OutputFolder)
        async throws
        -> (
            file: URL, seconds: [String: Double], corrections: [GlossaryReview.Correction]
        )
    {
        guard url.pathExtension.lowercased() == "txt",
            let text = try? String(contentsOf: url, encoding: .utf8),
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw InputError.invalidTranscript }
        let (minutes, corrections) = try await generateReviewed(transcript: text, meetingStart: meetingStart)
        let name = OutputNaming.basename(
            title: "regenerated", start: meetingStart ?? Date(), id: UUID(), timeZone: timeZone)
        let file = try output.saveMinutes(minutes.text, transcript: text, name: name, replace: false)
        return (file, minutes.stageSeconds, corrections)
    }
}

extension WrittenMinutes {
    static let timingKeys = [
        "llmServerStart", "llmFirstContent", "llmRemaining", "llmServerStop", "llmReview", "glossarySearch",
        "glossaryOverlap",
    ]
    var stageSeconds: [String: Double] {
        var seconds = [String: Double]()
        seconds["llmServerStart"] = serverStart?.inSeconds
        seconds["llmFirstContent"] = firstContent?.inSeconds
        seconds["llmRemaining"] = remaining?.inSeconds
        seconds["llmServerStop"] = serverStop?.inSeconds
        seconds["glossarySearch"] = glossarySearch?.inSeconds
        seconds["glossaryOverlap"] = glossaryOverlap?.inSeconds
        seconds["llmReview"] = review?.inSeconds
        return seconds
    }
}
