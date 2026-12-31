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
            speakers: VoiceStore(url: root.appendingPathComponent("data/voices.json")),
            timing: ProcessingTimeLog(url: root.appendingPathComponent("data/processing_times.jsonl")),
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
        let namedVoices = try await VoiceStore(url: root.appendingPathComponent("data/voices.json")).load()
        #expect(namedVoices.map(\.name) == ["田中"])

        try FileManager.default.removeItem(at: root.appendingPathComponent("data/voices.json"))
        let excluded = await runner.finish(
            job,
            decision: NamingDecision(
                names: ["相手側の話者1": "相手側の話者1"], confirmedByUser: true, excluded: ["相手側の話者1"]))
        let excludedText = try String(contentsOfFile: try #require(excluded.transcriptPath), encoding: .utf8)
        #expect(!excludedText.contains("相手です。"))
        #expect(excludedText.contains("自分です。"))
        let excludedVoices = try await VoiceStore(url: root.appendingPathComponent("data/voices.json")).load()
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
        let namedVoices = try await VoiceStore(url: root.appendingPathComponent("data/voices.json")).load()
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
        let excludedVoices = try await VoiceStore(url: root.appendingPathComponent("data/voices.json")).load()
        #expect(excludedVoices.isEmpty)
    }

    @Test func onlyOneSidedPlansPrefixSavedLabels() {
        #expect(LabelingPlan.remoteOnly(voiced()).currentLabel("話者1") == "相手側の話者1")
        #expect(LabelingPlan.remoteOnly(voiced()).currentLabel("相手側の話者1") == "相手側の話者1")
        #expect(LabelingPlan.localOnly(voiced()).currentLabel("話者1") == "マイク側の話者1")
        // どちらの側か決められない番号は、そのままにする。
        #expect(LabelingPlan.bothSides(remote: voiced(), local: voiced()).currentLabel("話者1") == "話者1")
        #expect(LabelingPlan.single(voiced()).currentLabel("話者1") == "話者1")
    }

    /// 前の版は、片側だけ話者を分けられた会議のラベルを、前置きなしで保存した。
    /// 名前の確認待ちと、名前が決まって仕上げ待ちの両方を、保存したファイルから再開して確かめる。
    @Test(arguments: [false, true])
    func jobsSavedWithoutPrefixesResume(decided: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("data/jobs.json")
        let diarizer = FakeDiarizer(results: [.remote: voiced()])
        var blocked = dependencies(diarizer: diarizer)
        let gate = Gate()
        blocked.writer = GatedWriter(gate: gate)
        let first = JobQueue(fileURL: file, runner: JobRunner(dependencies: blocked))
        let spec = try dualSpec()
        #expect(await first.enqueue(spec))
        try await waitUntil { await first.pendingNaming.count == 1 }
        let decision = NamingDecision(
            names: ["相手側の話者1": decided ? "田中" : "相手側の話者1"], confirmedByUser: true,
            excluded: decided ? [] : ["相手側の話者1"])
        if decided {
            await first.resolveNames(spec.id, decision: decision)
            try await waitUntil { await first.snapshot.first?.state == .writingMinutes }
        }
        await first.stop()
        await gate.open()
        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(saved.contains("相手側の話者1"))
        try Data(saved.replacingOccurrences(of: "相手側の話者1", with: "話者1").utf8).write(to: file)

        let restarted = JobQueue(
            fileURL: file, runner: JobRunner(dependencies: dependencies(diarizer: diarizer)))
        #expect(await restarted.restore())
        if !decided {
            let request = try #require(await restarted.pendingNaming.first?.naming)
            #expect(request.labels == ["相手側の話者1"])
            #expect(request.automaticNames == ["相手側の話者1": "相手側の話者1"])
            await restarted.resolveNames(spec.id, decision: decision)
        }
        try await waitUntil { await restarted.snapshot.first?.state == .done }
        let report = try #require(await restarted.snapshot.first?.report)
        let text = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(text.contains("自分です。"))
        #expect(text.contains("[00:00] 田中: 相手です。") == decided)
        #expect(text.contains("相手です。") == decided)
        await restarted.stop()
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<1_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("待ちきれなかった")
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
        let stored = try await VoiceStore(url: root.appendingPathComponent("data/voices.json")).load()
        #expect(stored.map(\.name) == ["宮崎"])
    }
}
