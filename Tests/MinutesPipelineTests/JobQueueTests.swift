import Foundation
import MinutesCore
import Testing
import os

@testable import MinutesPipeline

/// 手で進める時計（テスト用）。`advance(by:)` で時間を進めると、その時刻までの sleep が終わる。
final class ManualClock: Clock, @unchecked Sendable {
    // @unchecked Sendable: 中の値はすべてロックの中でだけ読み書きする。
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [(deadline: Instant, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .zero }
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                if deadline <= state.now { return true }
                state.sleepers.append((deadline, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
        try Task.checkCancellation()
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.now = state.now.advanced(by: duration)
            let due = state.sleepers.filter { $0.deadline <= state.now }.map(\.continuation)
            state.sleepers.removeAll { $0.deadline <= state.now }
            return due
        }
        for continuation in due { continuation.resume() }
    }
}

@Suite struct JobQueueTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "minutes-queue-\(UUID().uuidString)")

    /// `withVoice` のジョブは声の特徴が取れる（名前付けが要る）。
    private func runner() -> JobRunner {
        let line = TranscriptSegment(start: 0, end: 1, text: "はい")
        let voiced = Diarization(
            turns: [.init(start: 0, end: 1, speaker: "話者1")], speakingTimes: ["話者1": 5],
            embeddings: ["話者1": [1, 0]])
        return JobRunner(
            dependencies: PipelineDependencies(
                audio: FakeAudio(),
                transcriber: FakeTranscriber(segments: [.single: [line]]),
                diarizer: FakeDiarizer(results: [.single: voiced]),
                writer: FakeWriter(result: .success("# 議事録")),
                speakers: VoiceStore(url: root.appendingPathComponent("data/voices.json")),
                timing: ProcessingTimeLog(url: root.appendingPathComponent("data/processing_times.jsonl")),
                output: OutputFolder(root: root.appendingPathComponent("out")),
                gate: HeavyWorkGate(), template: "T"))
    }

    private func spec(_ title: String) throws -> JobSpec {
        JobSpec(
            title: title, meetingStart: nil, enqueuedAt: Date(),
            audio: .single(try FakeAudio.input(in: root, name: title + ".wav")))
    }

    /// 条件が満たされるまで待つ（最大 10 秒）。
    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<1_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("待ちきれなかった")
    }

    @Test func namingWaitDoesNotBlockNextJobAndResolvesLater() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = JobQueue(
            fileURL: root.appendingPathComponent("data/jobs.json"), runner: runner(), clock: ManualClock())
        let first = try spec("first")
        let second = try spec("second")
        await queue.enqueue(first)
        await queue.enqueue(second)
        // 2 件とも名前付け待ちまで進む（1 件目が待っていても 2 件目が進む）。
        try await waitUntil { await queue.pendingNaming.count == 2 }

        await queue.resolveNames(first.id, decision: NamingDecision(names: ["話者1": "田中"], confirmedByUser: true))
        try await waitUntil { await queue.snapshot.first { $0.spec.id == first.id }?.state == .done }
        let report = try #require(await queue.snapshot.first { $0.spec.id == first.id }?.report)
        #expect(report.protocolPath != nil)
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(transcript == "[00:00] 田中: はい")
        // 人が確かめた名前の声を覚える。
        #expect(
            try await VoiceStore(url: root.appendingPathComponent("data/voices.json")).load().map(\.name) == ["田中"])
        #expect(await queue.pendingNaming.map(\.spec.id) == [second.id])
        await queue.stop()
    }

    @Test func progressFollowsTheRunningStage() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let transcription = Gate()
        let writing = Gate()
        let line = TranscriptSegment(start: 0, end: 42, text: "はい")
        let voiced = Diarization(
            turns: [.init(start: 0, end: 1, speaker: "話者1")], speakingTimes: ["話者1": 5],
            embeddings: ["話者1": [1, 0]])
        let runner = JobRunner(
            dependencies: PipelineDependencies(
                audio: FakeAudio(),
                transcriber: GatedTranscriber(gate: transcription, inner: FakeTranscriber(segments: [.single: [line]])),
                diarizer: FakeDiarizer(results: [.single: voiced]),
                writer: GatedWriter(gate: writing),
                speakers: VoiceStore(url: root.appendingPathComponent("data/voices.json")),
                timing: ProcessingTimeLog(url: root.appendingPathComponent("data/processing_times.jsonl")),
                output: OutputFolder(root: root.appendingPathComponent("out")),
                gate: HeavyWorkGate(), template: "T"))
        let queue = JobQueue(
            fileURL: root.appendingPathComponent("data/jobs.json"), runner: runner, clock: ManualClock())
        let first = try spec("first")
        let second = try spec("second")
        await queue.enqueue(first)
        await queue.enqueue(second)

        try await waitUntil { await queue.progress.running?.stage == .transcribing }
        var progress = await queue.progress
        #expect(progress.running?.job.id == first.id)
        #expect(progress.running?.job.transcriptEnd == nil)
        #expect(progress.queued == 1)

        // 文字起こしを通すと、2 件とも名前付けを待つ（動いているジョブは無い）。
        await transcription.open()
        try await waitUntil { await queue.progress.awaitingNames.count == 2 }
        progress = await queue.progress
        #expect(progress.running == nil)
        #expect(progress.awaitingNames.map(\.id) == [first.id, second.id])
        #expect(progress.awaitingNames.first?.transcriptEnd == 42)

        await queue.resolveNames(first.id, decision: NamingDecision(names: ["話者1": "田中"], confirmedByUser: true))
        try await waitUntil { await queue.progress.running?.stage == .generatingMinutes }
        #expect(await queue.progress.awaitingNames.map(\.id) == [second.id])

        await writing.open()
        try await waitUntil { await queue.snapshot.first { $0.spec.id == first.id }?.state == .done }
        progress = await queue.progress
        #expect(progress.running == nil)
        #expect(progress.queued == 0)
        await queue.stop()
    }

    @Test func namingAutoConfirmsAfterTimeoutWithoutLearningVoices() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let queue = JobQueue(fileURL: root.appendingPathComponent("data/jobs.json"), runner: runner(), clock: clock)
        let job = try spec("auto")
        await queue.enqueue(job)
        try await waitUntil { await queue.pendingNaming.count == 1 }
        try await waitUntil { clock.sleeperCount == 1 }

        clock.advance(by: .seconds(23 * 3600))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await queue.pendingNaming.count == 1)

        clock.advance(by: .seconds(3600))
        try await waitUntil { await queue.snapshot.first?.state == .done }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("data/voices.json").path))
        await queue.stop()
    }

    @Test func restoreResumesWaitingAndKeepsNamingPending() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("data/jobs.json")
        let first = JobQueue(fileURL: file, runner: runner(), clock: ManualClock())
        let pending = try spec("pending")
        await first.enqueue(pending)
        try await waitUntil { await first.pendingNaming.count == 1 }
        await first.stop()

        // 落ちた後の起動を、新しい順番待ちで真似る。名前付け待ちはそのまま、待ちのジョブは処理される。
        let restarted = JobQueue(fileURL: file, runner: runner(), clock: ManualClock())
        await restarted.restore()
        #expect(await restarted.pendingNaming.map(\.spec.id) == [pending.id])
        let later = try spec("later")
        await restarted.enqueue(later)
        try await waitUntil { await restarted.pendingNaming.count == 2 }
        let data = try Data(contentsOf: file)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["schemaVersion"] as? Int == JobQueue.schemaVersion)
        await restarted.stop()
    }

    @Test func duplicateAfterRestartKeepsOneJobAndCompactsTerminalPayload() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("data/jobs.json")
        let first = JobQueue(fileURL: file, runner: runner())
        let job = try spec("duplicate")
        #expect(await first.enqueue(job))
        try await waitUntil { await first.pendingNaming.count == 1 }
        await first.stop()
        let next = JobQueue(fileURL: file, runner: runner())
        #expect(await next.enqueue(job))
        #expect(await next.snapshot.count == 1)
        #expect(await next.pendingNaming.count == 1)
        await next.resolveNames(job.id, decision: .init(names: ["話者1": "テスト"], confirmedByUser: false))
        try await waitUntil { await next.snapshot.first?.state == .done }
        let data = try String(contentsOf: file, encoding: .utf8)
        #expect(!data.contains("analyzed"))
        #expect(!data.contains("decision"))
        #expect(!data.contains("テスト"))
        #expect(!data.contains("duplicate"))
        #expect(!data.contains("Path"))
        #expect(!data.contains(root.lastPathComponent))
        await next.stop()
        let third = JobQueue(fileURL: file, runner: runner())
        #expect(await third.enqueue(job))
        var collision = try spec("different")
        collision.id = job.id
        #expect(await third.enqueue(collision) == false)
        #expect(await third.snapshot.isEmpty)
        await third.stop()
    }

    @Test func migrateOldFailureWithoutPersistingPrivateFields() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        struct Legacy: Codable {
            var schemaVersion = 1
            var jobs: [JobQueue.Entry]
        }
        let file = root.appendingPathComponent("jobs.json")
        let job = try spec("private_title")
        let entry = JobQueue.Entry(spec: job, state: .failed(stage: .transcribing, reason: "private_reason"))
        try JSONEncoder().encode(Legacy(jobs: [entry])).write(to: file)
        let queue = JobQueue(fileURL: file, runner: runner())
        #expect(await queue.restore())
        #expect(await queue.enqueue(job))
        #expect(await queue.snapshot.isEmpty)
        let data = try String(contentsOf: file, encoding: .utf8)
        #expect(!data.contains("private_"))
        #expect(!data.contains(root.lastPathComponent))
        #expect(data.contains("failed"))
        await queue.stop()
    }

    @Test func corruptOrFutureQueueIsNeverReplaced() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let job = try spec("recovery")
        let file = root.appendingPathComponent("jobs.json")
        for text in ["{", #"{"schemaVersion":2,"jobs":[]}"#, #"{"schemaVersion":99,"jobs":[]}"#] {
            try Data(text.utf8).write(to: file)
            let queue = JobQueue(fileURL: file, runner: runner())
            #expect(await queue.restore() == false)
            #expect(await queue.enqueue(job) == false)
            #expect(try String(contentsOf: file, encoding: .utf8) == text)
            #expect(await queue.snapshot.isEmpty)
        }
    }

    @Test func failureToPersistDoesNotStartWork() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("jobs.json")
        let queue = JobQueue(fileURL: file, runner: runner())
        #expect(await queue.restore())
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let job = try spec("cannotSave")
        #expect(await queue.enqueue(job) == false)
        #expect(await queue.snapshot.isEmpty)
        await queue.stop()
    }

    @Test func resumeRequiresAnalysis() {
        #expect(JobState.diarizing.resumePoint == .waiting)
        #expect(JobState.writingMinutes.resumePoint(hasAnalysis: false) == .waiting)
        #expect(JobState.awaitingNames(since: Date()).resumePoint(hasAnalysis: false) == .waiting)
        #expect(JobState.writingMinutes.resumePoint(hasAnalysis: true) == .writingMinutes)
    }

    @Test func restoredJobUsesOriginalOutputFolderAndTemplate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("data/jobs.json")
        let original = root.appendingPathComponent("first-choice")
        let first = JobQueue(fileURL: file, runner: runner())
        var job = try spec("settings")
        job.settings = JobSettings(
            output: SavedLocation(url: original, bookmark: nil), micLabel: "自分", options: .init(),
            customTemplate: "会議メモ")
        #expect(await first.enqueue(job))
        try await waitUntil { await first.pendingNaming.count == 1 }
        await first.stop()
        let restarted = JobQueue(fileURL: file, runner: runner())
        #expect(await restarted.restore())
        let recovered = try #require(await restarted.pendingNaming.first)
        #expect(recovered.spec.settings == job.settings)
        await restarted.resolveNames(job.id, decision: .init(names: [:], confirmedByUser: false))
        try await waitUntil { await restarted.snapshot.first?.state == .done }
        let item = try #require(await restarted.snapshot.first)
        #expect(item.report?.protocolPath?.hasPrefix(original.path + "/") == true)
        #expect(item.spec.settings == nil)
        #expect(item.report?.stages["processingElapsed"] != nil)
        await restarted.stop()
    }

    @Test func restoredJobFollowsFolderMovedWhileWaitingForNames() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("data/jobs.json")
        let original = root.appendingPathComponent("before", isDirectory: true)
        let moved = root.appendingPathComponent("after", isDirectory: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        let first = JobQueue(fileURL: file, runner: runner())
        var job = try spec("moved")
        job.settings = JobSettings(
            output: SavedLocation(choosing: original), micLabel: "自分", options: .init(), customTemplate: nil)
        #expect(await first.enqueue(job))
        try await waitUntil { await first.pendingNaming.count == 1 }
        await first.stop()
        try FileManager.default.moveItem(at: original, to: moved)

        let restarted = JobQueue(fileURL: file, runner: runner())
        #expect(await restarted.restore())
        await restarted.resolveNames(job.id, decision: .init(names: [:], confirmedByUser: false))
        try await waitUntil { await restarted.snapshot.first?.state == .done }
        let report = try #require(await restarted.snapshot.first?.report)
        #expect(report.protocolPath?.contains("/after/議事録/") == true)
        #expect(report.transcriptPath?.contains("/after/議事録/") == true)
        #expect(!FileManager.default.fileExists(atPath: original.path))
        await restarted.stop()
    }

    /// 保存先を変えても、順番待ちに入れたときの保存先は変わらない。退避先だけが、今の保存先になる。
    @Test func changingTheFallbackKeepsEachMeetingsOwnFolder() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original")
        let changed = root.appendingPathComponent("changed")
        let queue = JobQueue(fileURL: root.appendingPathComponent("data/jobs.json"), runner: runner())
        var chosen = try spec("chosen")
        chosen.settings = JobSettings(
            output: SavedLocation(url: original, bookmark: nil), micLabel: "自分", options: .init(),
            customTemplate: nil)
        // 会議ごとの保存先を持たない会議は、保存先が使えなくなった会議と同じく退避先に書く。
        let fallback = try spec("fallback")
        #expect(await queue.enqueue(chosen))
        #expect(await queue.enqueue(fallback))
        try await waitUntil { await queue.pendingNaming.count == 2 }

        await queue.setFallbackOutput(changed)
        for job in [chosen, fallback] {
            await queue.resolveNames(job.id, decision: .init(names: [:], confirmedByUser: false))
        }
        try await waitUntil { await queue.snapshot.allSatisfy { $0.state == .done } }
        let items = await queue.snapshot
        let minutes = { (id: UUID) in items.first { $0.spec.id == id }?.report?.protocolPath ?? "" }
        #expect(minutes(chosen.id).hasPrefix(original.path + "/"))
        #expect(minutes(fallback.id).hasPrefix(changed.path + "/"))
        await queue.stop()
    }

    @Test func cancelledDiarizationFailsTheJobWithoutMinutes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        struct ThrowingCancel: Diarizing {
            func diarize(_ tracks: [TrackAudio]) async throws(DiarizationError) -> [Track: Result<
                Diarization, DiarizationError
            >] {
                throw .cancelled
            }
        }
        let writer = FakeWriter(result: .success("# 議事録"))
        let runner = JobRunner(
            dependencies: PipelineDependencies(
                audio: FakeAudio(),
                transcriber: FakeTranscriber(segments: [.single: [TranscriptSegment(start: 0, end: 1, text: "はい")]]),
                diarizer: ThrowingCancel(),
                writer: writer,
                speakers: VoiceStore(url: root.appendingPathComponent("data/voices.json")),
                timing: ProcessingTimeLog(url: root.appendingPathComponent("data/processing_times.jsonl")),
                output: OutputFolder(root: root.appendingPathComponent("out")),
                gate: HeavyWorkGate(), template: "T"))
        let queue = JobQueue(fileURL: root.appendingPathComponent("data/jobs.json"), runner: runner)
        let job = try spec("cancel-queue")
        #expect(await queue.enqueue(job))
        try await waitUntil { await queue.snapshot.first?.state.isTerminal == true }
        let entry = try #require(await queue.snapshot.first)
        #expect(entry.state == .failed(stage: .diarizing, reason: "cancelled"))
        #expect(entry.report?.protocolPath == nil)
        #expect(await writer.seen.prompt == nil)
        await queue.stop()
    }

    @Test func stopDuringDiarizationKeepsStateAndRestartsFromTheBeginning() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("data/jobs.json")
        let started = Gate()
        let first = JobQueue(
            fileURL: file, runner: gatedDiarizationRunner(started: started), clock: ManualClock())
        let job = try spec("restart")
        #expect(await first.enqueue(job))
        try await waitUntil { await first.progress.running?.stage == .diarizing }
        #expect(await first.snapshot.first?.state == .diarizing)
        await first.stop()
        // 停止後は結果を捨てるので、取り消しでも失敗にはしない。
        #expect(await first.snapshot.first?.state == .diarizing)
        #expect(await first.snapshot.first?.report == nil)

        let restarted = JobQueue(fileURL: file, runner: runner(), clock: ManualClock())
        #expect(await restarted.restore())
        // 分析途中は最初からやり直すので、名前付け待ちまで進む。
        try await waitUntil { await restarted.pendingNaming.count == 1 }
        #expect(await restarted.pendingNaming.map(\.spec.id) == [job.id])
        await restarted.resolveNames(job.id, decision: .init(names: ["話者1": "テスト"], confirmedByUser: false))
        try await waitUntil { await restarted.snapshot.first?.state == .done }
        #expect(await restarted.snapshot.first?.report?.protocolPath != nil)
        await restarted.stop()
    }

    private func gatedDiarizationRunner(started: Gate) -> JobRunner {
        JobRunner(
            dependencies: PipelineDependencies(
                audio: FakeAudio(),
                transcriber: FakeTranscriber(segments: [.single: [TranscriptSegment(start: 0, end: 1, text: "はい")]]),
                diarizer: GatedDiarizer(started: started),
                writer: FakeWriter(result: .success("# 議事録")),
                speakers: VoiceStore(url: root.appendingPathComponent("data/voices.json")),
                timing: ProcessingTimeLog(url: root.appendingPathComponent("data/processing_times.jsonl")),
                output: OutputFolder(root: root.appendingPathComponent("out")),
                gate: HeavyWorkGate(), template: "T"))
    }
}

/// 開けるまで待たせる（処理の途中の様子を見るため）。
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

struct GatedTranscriber: Transcribing {
    let gate: Gate
    var inner: FakeTranscriber

    func transcribe(_ tracks: [TrackAudio], hints: [String]) async throws(TranscriptionError) -> TranscriptionBatch {
        await gate.wait()
        return try await inner.transcribe(tracks, hints: hints)
    }
}

struct GatedWriter: MinutesWriting {
    let gate: Gate

    func write(_ prompt: Prompt) async throws(WriterError) -> String {
        await gate.wait()
        return "# 議事録"
    }
}

/// 話者分離の開始を知らせ、取り消されるまで待つ。
struct GatedDiarizer: Diarizing {
    let started: Gate

    func diarize(_ tracks: [TrackAudio]) async throws(DiarizationError) -> [Track: Result<
        Diarization, DiarizationError
    >] {
        await started.open()
        do {
            try await Task.sleep(for: .seconds(3600))
        } catch {
            throw .cancelled
        }
        throw .cancelled
    }
}
