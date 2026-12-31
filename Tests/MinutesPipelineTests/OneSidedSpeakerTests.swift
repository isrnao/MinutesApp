import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

@Suite struct OneSidedSpeakerTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "minutes-onesided-\(UUID().uuidString)")
    private let start = Date(timeIntervalSince1970: 1_796_895_000)

    private func dependencies(diarizer: FakeDiarizer) -> PipelineDependencies {
        PipelineDependencies(
            audio: FakeAudio(),
            transcriber: FakeTranscriber(segments: [
                .remote: [TranscriptSegment(start: 0, end: 1, text: "相手です。")],
                .local: [TranscriptSegment(start: 0, end: 1, text: "自分です。")],
            ]),
            diarizer: diarizer, writer: FakeWriter(result: .success("# 議事録")),
            speakers: SpeakerStore(url: root.appendingPathComponent("data/voices.json")),
            timing: StageTimingLog(url: root.appendingPathComponent("data/processing_times.jsonl")),
            output: OutputFolder(root: root.appendingPathComponent("out")),
            gate: HeavyWorkGate(), template: "T",
            timeZone: TimeZone(identifier: "UTC")!, now: { Date(timeIntervalSince1970: 1_796_900_000) })
    }

    private func dualSpec() throws -> JobSpec {
        JobSpec(
            title: "定例", meetingStart: start, enqueuedAt: start,
            audio: .dual(
                app: try FakeAudio.input(in: root, name: "x_相手側.wav"),
                mic: try FakeAudio.input(in: root, name: "x_マイク.wav"), micDelay: 0))
    }

    private func voiced(_ speaker: String = "話者1") -> Diarization {
        Diarization(
            turns: [.init(start: 0, end: 1, speaker: speaker)], speakingTimes: [speaker: 1],
            embeddings: [speaker: [1, 0]])
    }

    @Test func remoteOnlyUsesPrefixedLabelsForNamesAndExclusion() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = JobRunner(dependencies: dependencies(diarizer: FakeDiarizer(results: [.remote: voiced()])))
        let spec = try dualSpec()
        let job = try await runner.analyze(spec).get()
        #expect(job.naming?.labels == ["相手側の話者1"])
        #expect(job.plan.combined?.embeddings.keys.sorted() == ["相手側の話者1"])

        let named = await runner.run(
            spec, naming: FixedNamingResolver(overrides: ["相手側の話者1": "田中"], confirmed: true))
        let namedText = try String(contentsOfFile: try #require(named.transcriptPath), encoding: .utf8)
        #expect(namedText.contains("[00:00] 田中: 相手です。"))
        #expect(namedText.contains("自分です。"))
        let namedVoices = try await SpeakerStore(url: root.appendingPathComponent("data/voices.json")).load()
        #expect(namedVoices.map(\.name) == ["田中"])

        try FileManager.default.removeItem(at: root.appendingPathComponent("data/voices.json"))
        let excluded = await runner.finish(
            job,
            decision: NamingDecision(
                names: ["相手側の話者1": "相手側の話者1"], confirmedByUser: true, excluded: ["相手側の話者1"]))
        let excludedText = try String(contentsOfFile: try #require(excluded.transcriptPath), encoding: .utf8)
        #expect(!excludedText.contains("相手です。"))
        #expect(excludedText.contains("自分です。"))
        let excludedVoices = try await SpeakerStore(url: root.appendingPathComponent("data/voices.json")).load()
        #expect(excludedVoices.isEmpty)

        let former = await runner.finish(
            job,
            decision: NamingDecision(
                names: [:], confirmedByUser: false, excluded: [SpeakerLabel.current("R_SPEAKER_0")]))
        let formerText = try String(contentsOfFile: try #require(former.transcriptPath), encoding: .utf8)
        #expect(!formerText.contains("相手です。"))
        #expect(formerText.contains("自分です。"))
    }

    @Test func localOnlyUsesPrefixedLabelsForNamesAndExclusion() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = JobRunner(dependencies: dependencies(diarizer: FakeDiarizer(results: [.local: voiced()])))
        let spec = try dualSpec()
        let job = try await runner.analyze(spec).get()
        #expect(job.naming?.labels == ["マイク側の話者1"])

        let named = await runner.finish(
            job, decision: NamingDecision(names: ["マイク側の話者1": "佐藤"], confirmedByUser: true))
        let namedText = try String(contentsOfFile: try #require(named.transcriptPath), encoding: .utf8)
        #expect(namedText.contains("[00:00] 相手側: 相手です。"))
        #expect(namedText.contains("[00:00] 佐藤: 自分です。"))
        let namedVoices = try await SpeakerStore(url: root.appendingPathComponent("data/voices.json")).load()
        #expect(namedVoices.map(\.name) == ["佐藤"])

        try FileManager.default.removeItem(at: root.appendingPathComponent("data/voices.json"))
        let excluded = await runner.finish(
            job,
            decision: NamingDecision(
                names: ["マイク側の話者1": "マイク側の話者1"], confirmedByUser: true,
                excluded: [SpeakerLabel.current("M_SPEAKER_0")]))
        let excludedText = try String(contentsOfFile: try #require(excluded.transcriptPath), encoding: .utf8)
        #expect(excludedText.contains("相手です。"))
        #expect(!excludedText.contains("自分です。"))
        let excludedVoices = try await SpeakerStore(url: root.appendingPathComponent("data/voices.json")).load()
        #expect(excludedVoices.isEmpty)
    }

    @Test func savedUnprefixedOneSidedLabelsBecomeOfficial() throws {
        let remote = LabelingPlan.remoteOnly(voiced())
        #expect(remote.officialLabel("話者1") == "相手側の話者1")
        #expect(remote.officialLabel("R_SPEAKER_0") == "相手側の話者1")
        #expect(remote.officialLabel("相手側の話者1") == "相手側の話者1")
        #expect(LabelingPlan.localOnly(voiced()).officialLabel("話者1") == "マイク側の話者1")
        #expect(LabelingPlan.localOnly(voiced()).officialLabel("M_SPEAKER_0") == "マイク側の話者1")
        // 両側成功では、前置きなしの同じ番号をどちらかへ寄せない。
        let both = LabelingPlan.bothSides(remote: voiced(), local: voiced())
        #expect(both.officialLabel("話者1") == "話者1")
        #expect(both.officialLabel("R_SPEAKER_0") == "相手側の話者1")
        #expect(both.officialLabel("M_SPEAKER_0") == "マイク側の話者1")
        #expect(LabelingPlan.single(voiced()).officialLabel("話者1") == "話者1")

        let request = NamingRequest(
            jobID: UUID(), labels: ["話者1"],
            matches: ["話者1": .init(assignedName: "話者1", topCandidates: [], isMatched: false)],
            speakingTimes: ["話者1": 1], suggestedExclusions: ["話者1"])
        let aligned = remote.aligned(request)
        #expect(aligned.labels == ["相手側の話者1"])
        #expect(aligned.automaticNames == ["相手側の話者1": "相手側の話者1"])
        #expect(aligned.suggestedExclusions == ["相手側の話者1"])

        let job = AnalyzedJob(
            spec: JobSpec(
                title: "定例", meetingStart: start, enqueuedAt: start,
                audio: .dual(
                    app: URL(fileURLWithPath: "/tmp/x_相手側.wav"), mic: URL(fileURLWithPath: "/tmp/x_マイク.wav"),
                    micDelay: 0)),
            name: "定例", viability: .bothSides, echo: .notMeasured, segments: [], plan: remote, naming: request,
            warnings: [], stageSeconds: [:], transcriptPath: "/tmp/架空.txt")
        let restored = try JSONDecoder().decode(AnalyzedJob.self, from: JSONEncoder().encode(job))
        #expect(restored.naming?.labels == ["相手側の話者1"])
        #expect(restored.naming?.matches["相手側の話者1"]?.assignedName == "相手側の話者1")

        let bothJob = AnalyzedJob(
            spec: job.spec, name: "定例", viability: .bothSides, echo: .notMeasured, segments: [], plan: both,
            naming: NamingRequest(
                jobID: UUID(), labels: ["話者1"],
                matches: ["話者1": .init(assignedName: "話者1", topCandidates: [], isMatched: false)],
                speakingTimes: ["話者1": 1]),
            warnings: [], stageSeconds: [:], transcriptPath: "/tmp/架空.txt")
        let bothRestored = try JSONDecoder().decode(AnalyzedJob.self, from: JSONEncoder().encode(bothJob))
        #expect(bothRestored.naming?.labels == ["話者1"])
    }

    @Test func savedUnprefixedDecisionStillNamesAndExcludes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = JobRunner(dependencies: dependencies(diarizer: FakeDiarizer(results: [.remote: voiced()])))
        var job = try await runner.analyze(try dualSpec()).get()
        job.naming = NamingRequest(
            jobID: job.spec.id, labels: ["話者1"],
            matches: ["話者1": .init(assignedName: "話者1", topCandidates: [], isMatched: false)],
            speakingTimes: ["話者1": 1])
        let named = await runner.finish(
            job, decision: NamingDecision(names: ["話者1": "田中"], confirmedByUser: true))
        let namedText = try String(contentsOfFile: try #require(named.transcriptPath), encoding: .utf8)
        #expect(namedText.contains("[00:00] 田中: 相手です。"))

        let excluded = await runner.finish(
            job, decision: NamingDecision(names: ["話者1": "話者1"], confirmedByUser: false, excluded: ["話者1"]))
        let excludedText = try String(contentsOfFile: try #require(excluded.transcriptPath), encoding: .utf8)
        #expect(!excludedText.contains("相手です。"))
        #expect(excludedText.contains("自分です。"))
    }

    @Test func bothSidesExclusionStillDropsTheMicrophoneSpeaker() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = JobRunner(
            dependencies: dependencies(diarizer: FakeDiarizer(results: [.remote: voiced(), .local: voiced()])))
        let report = await runner.run(
            try dualSpec(),
            naming: FixedNamingResolver(
                overrides: ["相手側の話者1": "宮崎"], confirmed: true, excluded: ["マイク側の話者1"]))
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(transcript == "[00:00] 宮崎: 相手です。")
        let stored = try await SpeakerStore(url: root.appendingPathComponent("data/voices.json")).load()
        #expect(stored.map(\.name) == ["宮崎"])
    }
}
