import Foundation
import MinutesCore
import os

/// 画面に流す知らせ。
package enum QueueEvent: Sendable, Equatable {
    case changed
    case storageFailure
    /// 名前付けを人に聞く。
    case namingRequested(AnalyzedJob)
    case finished(JobReport)
}

/// ジョブの順番待ち・保存・再開。
///
/// - 1 件ずつ順に処理する。名前付けを待つジョブがあっても、次のジョブの処理は進める。
/// - 一覧は `jobs.json`（`schemaVersion` つき）に、変わるたびに丸ごと置き換えて保存する。起動したら読み、続きから処理する。
/// - 名前付けは、時計に合わせて `Tuning.namingAutoConfirmAfter`（24 時間）で、照合の結果のまま確定する。
package actor JobQueue {
    package struct Entry: Sendable, Codable, Equatable {
        package var spec: JobSpec
        package var state: JobState
        package var analyzed: AnalyzedJob?
        package var decision: NamingDecision?
        package var report: JobReport?
    }

    package static let schemaVersion = 2
    /// 終わったジョブを一覧に残す数。
    package static let keptFinishedJobs = 200

    private let store: JobQueueStore
    private var runner: JobRunner
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private let namingTimeout: Duration
    private let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "queue")

    private var restored = false
    private var suspended = false
    private var entries: [Entry] = []
    private var history: [JobQueueStore.History] = []
    private var worker: Task<Void, Never>?
    private var namingTimers: [UUID: Task<Void, Never>] = [:]
    /// 今動かしているジョブと段階と、その段階を始めた時刻（画面の進み具合のため。保存しない）。
    private var running: (id: UUID, stage: JobStage, since: Date)?
    private let continuation: AsyncStream<QueueEvent>.Continuation
    package nonisolated let events: AsyncStream<QueueEvent>

    package init(
        fileURL: URL,
        runner: JobRunner,
        clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { Date() },
        namingTimeout: Duration = Tuning.namingAutoConfirmAfter
    ) {
        store = JobQueueStore(fileURL: fileURL)
        self.runner = runner
        self.clock = clock
        self.now = now
        self.namingTimeout = namingTimeout
        // 画面は最新の様子だけ分かればよいので、古い知らせは捨てる。名前付けの依頼は一覧（`entries`）からも読める。
        (events, continuation) = AsyncStream.makeStream(of: QueueEvent.self, bufferingPolicy: .bufferingNewest(16))
    }

    // MARK: - 外から

    /// 保存した一覧を読み、途中のジョブを続きから処理する。起動したときに 1 回呼ぶ。
    @discardableResult
    package func restore() -> Bool {
        guard !suspended else { return false }
        if restored { return true }
        let migrating: Bool
        do {
            let saved = try store.load()
            migrating = saved.migrating
            entries = saved.jobs.map(Self.resumed)
            history = saved.history
        } catch {
            continuation.yield(.storageFailure)
            return false
        }
        restored = true
        guard save(verifyMigration: migrating) else { return false }
        for entry in entries {
            if case .awaitingNames(let since) = entry.state { armNamingTimer(entry.spec.id, since: since) }
        }
        kick()
        return true
    }

    /// 永続化が成功した録音だけを受け取る。同じ目印が残っても二重に処理しない。
    @discardableResult
    package func enqueue(_ spec: JobSpec) -> Bool {
        guard restore() else { return false }
        if let existing = entries.first(where: { $0.spec.id == spec.id }) {
            return existing.spec.recordings == spec.recordings && existing.spec.audio == spec.audio
        }
        if let finished = history.first(where: { $0.id == spec.id }) {
            return (try? JobQueueStore.History.fingerprint(spec)) == finished.fingerprint
        }
        entries.append(Entry(spec: spec, state: .waiting))
        guard save() else {
            entries.removeLast()
            return false
        }
        continuation.yield(.changed)
        kick()
        return true
    }

    /// 名前付けの結果を受け取り、議事録の作成へ進める。
    package func resolveNames(_ jobID: UUID, decision: NamingDecision) {
        guard !suspended, let index = entries.firstIndex(where: { $0.spec.id == jobID }),
            case .awaitingNames = entries[index].state
        else { return }
        namingTimers.removeValue(forKey: jobID)?.cancel()
        entries[index].decision = decision
        transition(index, .namesResolved)
        kick()
    }

    package var snapshot: [Entry] { entries }
    /// 一覧が、実際の処理の様子を表しているか。
    var isTracking: Bool { restored && !suspended }

    /// 画面に出す進み具合のもと。
    package struct Progress: Sendable, Equatable {
        package struct Job: Sendable, Equatable {
            package var id: UUID
            package var audio: JobSpec.Audio
            /// 文字起こしの最後の行の終わり（秒）。録音を移したあとで音声を読めないときに使う。
            package var transcriptEnd: Double?
        }

        package struct Running: Sendable, Equatable {
            package var job: Job
            package var stage: JobStage
            package var since: Date
        }

        package var running: Running?
        /// 名前付けを待っているジョブ（古い順）。
        package var awaitingNames: [Job]
        /// 動いているジョブと名前付け待ちのほかに、順番を待っている数。
        package var queued: Int
    }

    package var progress: Progress {
        func job(_ entry: Entry) -> Progress.Job {
            Progress.Job(
                id: entry.spec.id, audio: entry.spec.audio,
                transcriptEnd: entry.analyzed?.segments.lazy.map(\.end).max())
        }
        var result = Progress(running: nil, awaitingNames: [], queued: 0)
        for entry in entries where !entry.state.isTerminal {
            if let running, running.id == entry.spec.id {
                result.running = Progress.Running(job: job(entry), stage: running.stage, since: running.since)
            } else if case .awaitingNames = entry.state {
                result.awaitingNames.append(job(entry))
            } else {
                result.queued += 1
            }
        }
        return result
    }

    /// 名前付けを待っているジョブ（画面に出す）。
    package var pendingNaming: [AnalyzedJob] {
        entries.compactMap { entry in
            guard case .awaitingNames = entry.state else { return nil }
            return entry.analyzed
        }
    }

    /// 動いている処理は止めず、保存先が使えなくなったときの退避先だけを替える。
    package func setFallbackOutput(_ root: URL) {
        runner.setFallbackOutput(root)
    }

    package func stop() {
        suspended = true
        worker?.cancel()
        for timer in namingTimers.values { timer.cancel() }
    }

    // MARK: - 処理

    /// 処理の担い手を 1 つだけ動かす。仕事が無くなったら終わる。
    private func kick() {
        guard !suspended, worker == nil else { return }
        // 投げたままにする Task: 担い手はこの actor が持ち、終わったら自分で nil に戻す。stop() で取り消せる。
        worker = Task(priority: .utility) { [weak self] in
            while let self, let next = await self.nextWork() {
                await self.perform(next)
            }
            await self?.workerFinished()
        }
    }

    private func workerFinished() {
        worker = nil
        // 終わる間に積まれた仕事があれば、もう一度動かす。
        if nextWork() != nil { kick() }
    }

    private enum Work {
        case analyze(JobSpec)
        case finish(AnalyzedJob, NamingDecision?)
    }

    /// 次の仕事。名前の決まったジョブの仕上げを、新しいジョブの分析より先にする（先に録った会議から終える）。
    private func nextWork() -> Work? {
        guard !suspended else { return nil }
        if let entry = entries.first(where: { $0.state == .writingMinutes }), let analyzed = entry.analyzed {
            return .finish(analyzed, entry.decision)
        }
        if let entry = entries.first(where: { $0.state == .waiting }) {
            return .analyze(entry.spec)
        }
        return nil
    }

    private func perform(_ work: Work) async {
        switch work {
        case .analyze(let spec):
            guard let index = index(of: spec.id) else { return }
            running = (spec.id, .transcribing, now())
            guard transition(index, .start) else {
                running = nil
                return
            }
            let result = await runner.analyze(spec) { [weak self] stage in
                if stage == .diarizing { await self?.markTranscribed(spec.id) }
            }
            running = nil
            guard !suspended, let index = self.index(of: spec.id) else { return }
            switch result {
            case .success(let analyzed):
                entries[index].analyzed = analyzed
                if entries[index].state == .transcribing { transition(index, .transcribed) }
                let date = now()
                guard transition(index, .diarized(needsNaming: analyzed.naming != nil, at: date)) else { return }
                if analyzed.naming != nil {
                    armNamingTimer(spec.id, since: date)
                    continuation.yield(.namingRequested(analyzed))
                }
            case .failure(let failure):
                let report = JobReport(
                    jobID: spec.id, name: spec.basename(), state: "error", error: String(describing: failure),
                    warnings: spec.recordingWarnings ?? [], transcriptPath: nil, protocolPath: nil, echo: .notMeasured,
                    viability: nil,
                    stages: [:],
                    peakFootprintBytes: nil)
                entries[index].report = report
                // 取り消しは議事録へ進まない。それ以外の失敗は、今の段階に合わせて送る。
                let event: JobEvent
                if failure == .cancelled {
                    event = .cancelled
                } else if entries[index].state == .diarizing {
                    event = .stageFailed(.diarizing, reason: String(describing: failure))
                } else {
                    event = .stageFailed(.transcribing, reason: String(describing: failure))
                }
                guard transition(index, event) else {
                    return
                }
                continuation.yield(.finished(report))
            }
        case .finish(let analyzed, let decision):
            running = (analyzed.spec.id, .generatingMinutes, now())
            continuation.yield(.changed)
            let report = await runner.finish(analyzed, decision: decision)
            running = nil
            guard !suspended, let index = index(of: analyzed.spec.id) else { return }
            entries[index].report = report
            guard transition(index, .minutesWritten) else { return }
            continuation.yield(.finished(report))
        }
    }

    private func markTranscribed(_ id: UUID) {
        guard let index = index(of: id), entries[index].state == .transcribing else { return }
        if running?.id == id { running = (id, .diarizing, now()) }
        transition(index, .transcribed)
    }

    private func armNamingTimer(_ id: UUID, since: Date) {
        namingTimers[id]?.cancel()
        let remaining = max(0, namingTimeout.inSeconds - now().timeIntervalSince(since))
        let clock = self.clock
        // 投げたままにする Task: 時計が来たら自動で確定する。名前が先に決まれば resolveNames で取り消す。
        namingTimers[id] = Task { [weak self] in
            do {
                try await clock.sleep(for: .seconds(remaining), tolerance: .seconds(60))
            } catch {
                return
            }
            await self?.autoConfirm(id)
        }
    }

    /// 照合の結果のまま確定する。人が確かめていないので、声は覚えない。
    private func autoConfirm(_ id: UUID) {
        guard let entry = entries.first(where: { $0.spec.id == id }), case .awaitingNames = entry.state,
            let request = entry.analyzed?.naming
        else { return }
        logger.info("naming_auto_confirmed job=\(OutputNaming.shortID(id), privacy: .public)")
        resolveNames(id, decision: NamingDecision(names: request.automaticNames, confirmedByUser: false))
    }

    @discardableResult
    private func transition(_ index: Int, _ event: JobEvent) -> Bool {
        guard !suspended else { return false }
        do {
            entries[index].state = try entries[index].state.applying(event)
        } catch {
            // ありえない移り方。状態を変えずに記録だけ残す（落とさない）。
            logger.fault(
                "invalid_transition job=\(OutputNaming.shortID(self.entries[index].spec.id), privacy: .public)")
            return false
        }
        if entries[index].state.isTerminal {
            entries[index].spec.settings = nil
            entries[index].analyzed = nil
            entries[index].decision = nil
            do {
                history.append(try JobQueueStore.History(entries[index]))
            } catch {
                suspended = true
                continuation.yield(.storageFailure)
                return false
            }
            trimFinished()
        }
        guard save() else { return false }
        continuation.yield(.changed)
        return true
    }

    private func index(of id: UUID) -> Int? { entries.firstIndex { $0.spec.id == id } }

    private func trimFinished() {
        guard history.count > Self.keptFinishedJobs else { return }
        let count = history.count - Self.keptFinishedJobs
        let drop = Set(history.prefix(count).map(\.id))
        history.removeFirst(count)
        entries.removeAll { drop.contains($0.spec.id) }
    }

    private func save(verifyMigration: Bool = false) -> Bool {
        do {
            try store.save(entries, history: history, verifyMigration: verifyMigration)
            return true
        } catch {
            suspended = true
            logger.error("queue_save_failed")
            continuation.yield(.storageFailure)
            return false
        }
    }

    private static func resumed(_ entry: Entry) -> Entry {
        var entry = entry
        entry.state = entry.state.resumePoint(hasAnalysis: entry.analyzed?.spec.id == entry.spec.id)
        if entry.state == .waiting {
            entry.analyzed = nil
            entry.decision = nil
        } else if let plan = entry.analyzed?.plan, let decision = entry.decision {
            // 名前が決まって仕上げ待ちの、前置きなしラベルも正式ラベルへそろえる。
            entry.decision = plan.aligned(decision)
        }
        return entry
    }
}

extension Duration {
    /// 秒（Double）。
    package var inSeconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
