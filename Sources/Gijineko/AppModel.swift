import AVFoundation
import AppKit
import Dispatch
import MinutesAudio
import MinutesCore
import MinutesPipeline
import MinutesRuntime
import Observation
import os

/// 画面の状態と、部品のつなぎ。部品を組み立てるのはここだけ。
@Observable
final class AppModel {
    enum Phase: Equatable {
        case idle
        case watching
        /// `app` は録っているアプリの表示名（会議名は画面に出さない）。
        /// `confirmingEnd` は、会議の手がかりが消えて、終わったかを確かめている間だけ true。
        case recording(app: String, confirmingEnd: Bool)
    }

    let settings: AppSettings
    let modelSettings = ModelSettings()
    private(set) var phase: Phase = .idle
    private(set) var pendingNaming: [AnalyzedJob] = []
    private(set) var underMemoryPressure = false
    @ObservationIgnored private var memoryEvents: (any DispatchSourceMemoryPressure)?
    /// 直すまでメニューに残す問題。
    private var activeProblems: Set<AppProblem> = []
    var problems: [AppProblem] { AppProblem.allCases.filter(activeProblems.contains) }
    /// 終わった会議の結果。
    private(set) var results = MeetingResults()
    /// 議事録の処理の進み具合（メニューとアイコン）。
    let monitor = ProcessingMonitor()
    private(set) var microphonePermission = PermissionState.undecided

    private var queue: JobQueue?
    @ObservationIgnored private var started = false
    private var watcher: Task<Void, Never>?
    private var recoveryRetry: Task<Void, Never>?
    private var eventsTask: Task<Void, Never>?
    private var session: (any RecordingControl)?
    private var detector = MeetingDetector()
    private var endPolicy = MeetingEndPolicy()
    private var activeMeeting: DetectedMeeting?
    private(set) var recordingCandidates = SystemSnapshotProvider.recordingCandidates()
    private var recordingAppID: String?
    private var recordingID: UUID?
    /// 準備を始めてから、順番待ちに入れるか破棄し終えるまでの録音。この間は、ほかの音を出さない（録音に混ざるため）。
    /// 前の録音の仕上げの間に次の録音が始まることがあるので、集合で持つ。
    @ObservationIgnored private var unfinishedRecordings: Set<UUID> = []
    /// 自動で始めた録音を、取り消して破棄できる間だけ true。
    private(set) var canDecline = false
    /// 録音を始めたあとの見守り（取り消しの期限と、相手の音が届いているか）。
    @ObservationIgnored private var recordingChecks: [Task<Void, Never>] = []
    let notifier = RecordingNotifier()
    /// 会議の手がかりが消えた時刻。途切れの長さをログに残すために使う。
    private var signalLostAt: ContinuousClock.Instant?
    private var activity: (any NSObjectProtocol)?
    private var wakeObserver: (any NSObjectProtocol)?
    private var menuObservers: [any NSObjectProtocol] = []
    private let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "app")
    let naming = NamingWindowController()
    /// 保存した議事録と録音の画面。
    let library = LibraryWindowController()
    /// 設定の画面を開く。SwiftUI の環境にある操作なので、常に出ているメニューバーの印から受け取る。
    @ObservationIgnored var openSettings: () -> Void = {}

    private let dataDirectory: URL
    @ObservationIgnored private let makeSession: MakeSession
    /// 用語集（画面で編集し、議事録を作るたびに読む）。
    let glossary: GlossaryStore
    private let builtInTemplate: BuiltInTemplate
    /// 標準テンプレートの編集画面の状態。
    let templateEditor: TemplateEditor
    /// 名前を付けた人の声。名前付けの候補と設定画面での編集に使う。
    let speakers: SpeakerStore
    private var stagingDirectory: URL { dataDirectory.appendingPathComponent("recordings-staging", isDirectory: true) }
    private var jobsFile: URL { dataDirectory.appendingPathComponent("jobs.json") }

    /// 引数はテストで差し替える。
    init(
        settings: AppSettings = AppSettings(), dataDirectory: URL = AppIdentity.defaultDataDirectory(),
        makeSession: @escaping MakeSession = AppModel.makeSession
    ) {
        self.settings = settings
        self.dataDirectory = dataDirectory
        PipelineConfiguration.renameFormerDataFiles(in: dataDirectory)
        self.makeSession = makeSession
        glossary = PipelineConfiguration.glossary(in: dataDirectory)
        speakers = PipelineConfiguration.speakers(in: dataDirectory)
        let template = PipelineConfiguration.builtInTemplate(in: dataDirectory)
        builtInTemplate = template
        templateEditor = TemplateEditor(store: template)
        connectLibrary()
    }

    /// 履歴の画面と、処理・録音・試聴・通知のつなぎ。
    private func connectLibrary() {
        let model = library.model
        model.currentProtection = { [weak self] in await self?.outputProtection() ?? .unknown }
        model.openSettings = { [weak self] in
            self?.settings.pane = .general
            self?.openSettings()
        }
        model.documentRemoved = { [weak self] url in
            self?.results.documentRemoved(url)
            self?.notifier.withdrawCompletion(of: url)
        }
        // 会議の録音と、話者の試聴の音を重ねない。
        model.playback.willPlay = { [weak self] in self?.naming.player.stop() }
        naming.player.willPlay = { [weak self] in self?.library.model.playback.pause() }
    }

    /// 履歴から動かしてはいけない会議。
    private func outputProtection() async -> OutputProtection {
        let jobs: OutputProtection
        if let queue {
            jobs = await queue.protection
        } else {
            let file = jobsFile
            jobs = await Task.detached(priority: .userInitiated) { JobQueue.savedProtection(at: file) }.value
        }
        return jobs.adding(unfinishedRecordings)
    }

    private func soundsChanged() {
        let recording = !unfinishedRecordings.isEmpty
        library.model.playback.setRecording(recording)
        naming.player.setRecording(recording)
    }

    /// 起動したときに 1 回呼ぶ（アイコンが変わって呼び直されても、2 回目からは何もしない）。
    func start() {
        guard !started else { return }
        started = true
        Composition.enableOfflineMode()
        // 常駐アプリなので、macOS に終了させない。
        ProcessInfo.processInfo.disableAutomaticTermination("Gijineko stays resident")
        observeMemoryPressure()
        checkPermissions()
        notifier.onDecline = { [weak self] id in
            Task { await self?.declineRecording(id) }
        }
        notifier.onOpen = { [weak self] meeting in
            guard let self else { return }
            if let meeting {
                self.open(meeting)
            } else if let folder = self.settings.outputFolder {
                NSWorkspace.shared.open(folder)
            }
        }
        notifier.start()
        configurePipeline()
        // MenuBarExtra の表示時に呼ばれる。会議や出力先の情報は記録しない。
        let ready = queue != nil
        let problems = missingPermissions.count
        logger.notice(
            "menu_bar_started pipeline=\(ready, privacy: .public) permissionIssues=\(problems, privacy: .public)")
        observeWake()
        observeMenuAndActivation()
        if settings.autoRecord { startWatching() }
    }

    /// 空き容量を定期的に調べず、macOS の状態変化で更新する。
    private func observeMemoryPressure() {
        guard memoryEvents == nil else { return }
        let events = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        memoryEvents = events
        events.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let event = self.memoryEvents?.data else { return }
                self.underMemoryPressure = event.contains(.critical) || event.contains(.warning)
            }
        }
        events.activate()
    }

    /// 既に動いているキューは処理途中で差し替えない。
    func activateImportedPack() -> String {
        if queue != nil {
            return "モデルを追加しました。処理が終わってからアプリを再起動してください。"
        }
        configurePipeline()
        return queue == nil
            ? "モデルを追加しました。" + (problems.first.map { $0.message + "。" } ?? "") : "モデルを追加しました。"
    }

    // MARK: - 順番待ち

    /// 出力フォルダとテンプレートから、部品を組み立てる。キューは一度だけ作る。
    /// 保存先を変えたあとは、一覧の場所と、使えなくなったときの退避先だけを今の保存先へ替える。
    func configurePipeline() {
        library.model.setRoot(settings.outputFolder)
        if let queue {
            if let output = settings.output, output.isUsable {
                let root = output.url
                Task { await queue.setFallbackOutput(root) }
            }
            return
        }
        activeProblems.subtract([
            .outputFolderMissing, .outputFolderUnusable, .speechModelMissing, .builtInTemplateUnreadable,
        ])
        guard let output = settings.output else {
            activeProblems.insert(.outputFolderMissing)
            return
        }
        // 長い処理の後で保存に失敗しないよう、始める前に確かめる。録音は、選び直すまで作業フォルダに残る。
        guard output.isUsable else {
            activeProblems.insert(.outputFolderUnusable)
            return
        }
        var configuration = PipelineConfiguration(
            outputRoot: output.url, dataDirectory: dataDirectory, micLabel: settings.micLabel)
        guard configuration.canTranscribe else {
            activeProblems.insert(.speechModelMissing)
            return
        }
        configuration.jobOptions = { AppSettings.currentJobOptions() }
        var dependencies: PipelineDependencies
        do {
            dependencies = try Composition.dependencies(configuration)
        } catch {
            activeProblems.insert(.builtInTemplateUnreadable)
            return
        }
        let systemPressure = dependencies.underMemoryPressure
        dependencies.underMemoryPressure = { [weak self] in
            if await systemPressure() { return true }
            return await self?.underMemoryPressure ?? true
        }
        dependencies.isRecording = { [weak self] in
            await MainActor.run { self?.session != nil }
        }
        let queue = JobQueue(fileURL: jobsFile, runner: JobRunner(dependencies: dependencies))
        self.queue = queue
        // 保管した録音は、このあとの recoverRecordings() が拾い直す。
        activeProblems.remove(.recordingHeld)
        eventsTask = Task { [weak self, dataDirectory] in
            guard await queue.restore() else {
                self?.activeProblems.insert(.queueUnavailable)
                return
            }
            // 名前付けを待っている会議があれば、起動し直したときにも画面を出す（知らせは来ないので、ここで読む）。
            let pending = await queue.pendingNaming
            await MainActor.run {
                self?.pendingNaming = pending
                self?.showPendingNaming()
            }
            await self?.monitor.reloadEstimator(from: dataDirectory)
            await self?.monitor.refresh(from: queue)
            await self?.recoverRecordings()
            for await event in queue.events {
                await self?.handle(event)
            }
        }
    }

    private func handle(_ event: QueueEvent) async {
        guard let queue else { return }
        pendingNaming = await queue.pendingNaming
        if case .finished = event { await monitor.reloadEstimator(from: dataDirectory) }
        await monitor.refresh(from: queue)
        updateActivity()
        switch event {
        case .namingRequested(let job):
            naming.show(job, model: self)
        case .finished(let report):
            // 失敗したジョブの録音は作業フォルダに残るので、場所を一覧から取る。
            let recordings = await queue.snapshot.first { $0.spec.id == report.jobID }?.spec.recordings
            let meeting = FinishedMeeting(report: report, recordings: recordings)
            results.add(meeting)
            notifier.minutesCompleted(meeting)
            library.model.refreshSoon()
        case .storageFailure:
            activeProblems.insert(.queueNotSaved)
        case .changed:
            if monitor.busy, results.latest != nil { results.processingStarted() }
        }
        await library.model.updateProtection()
    }

    /// 終わった会議の議事録・文字起こし・録音を開く。失敗と警告は、開いたらメニューから消す。
    func open(_ meeting: FinishedMeeting) {
        if meeting.needsAttention { results.resolve(meeting.id) }
        notifier.withdrawCompletion(meeting.id)
        switch meeting.outcome {
        case .minutes(let url), .transcriptOnly(let url, _):
            guard FileManager.default.fileExists(atPath: url.path) else {
                results.resolve(meeting.id)
                showMissingOutput()
                return
            }
            if case .minutes = meeting.outcome, !settings.openMinutesExternally {
                library.open(url)
            } else {
                // 開くアプリが決まっていない形式なら、Finder で場所を見せる。
                if !NSWorkspace.shared.open(url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        case .failed(let recording):
            if let recording, FileManager.default.fileExists(atPath: recording.path) {
                NSWorkspace.shared.activateFileViewerSelecting([recording])
            } else if let folder = settings.outputFolder {
                NSWorkspace.shared.open(folder)
            }
        }
    }

    private func showMissingOutput() {
        let alert = NSAlert()
        alert.messageText = "ファイルが見つかりません"
        alert.informativeText = "移動または削除された可能性があります。"
        alert.addButton(withTitle: "閉じる")
        if settings.outputFolder != nil { alert.addButton(withTitle: "保存先を開く") }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn, let folder = settings.outputFolder {
            NSWorkspace.shared.open(folder)
        }
    }

    /// 名前付けの画面から呼ぶ。
    func resolveNames(_ job: AnalyzedJob, names: [String: String], confirmed: Bool, excluded: Set<String>) {
        guard let queue else { return }
        Task {
            await queue.resolveNames(
                job.spec.id, decision: NamingDecision(names: names, confirmedByUser: confirmed, excluded: excluded))
            pendingNaming = await queue.pendingNaming
            // 確認のボタンの件数を、開ける会議の一覧とそろえる。
            await monitor.refresh(from: queue)
            // イベント側の読み直しと重なると、こちらが最後になる。スリープの防止もここで合わせる。
            updateActivity()
        }
    }

    func showPendingNaming() {
        if let job = pendingNaming.first { naming.show(job, model: self) }
    }

    /// 落ちた録音を拾い直して、順番待ちに入れる。
    private func recoverRecordings() async {
        let directory = stagingDirectory
        let scan = await Task.detached(priority: .utility) { RecordingRecovery.scan(in: directory) }.value
        for recording in scan.recordings { await enqueue(recording) }
        let deferred = scan.deferred
        guard !deferred.isEmpty else { return }
        // キューのイベント受信を止めずに、録音直後の異常終了をもう一度だけ調べる。
        recoveryRetry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(31)) } catch { return }
            guard let self else { return }
            let retry = await Task.detached(priority: .utility) {
                RecordingRecovery.scan(in: directory, retry: deferred)
            }.value
            for recording in retry.recordings { await self.enqueue(recording) }
        }
    }

    private func enqueue(_ recording: FinishedRecording) async {
        guard let queue, let output = settings.output else {
            activeProblems.insert(.recordingHeld)
            return
        }
        let selected = settings.template
        let micLabel = settings.micLabel
        let jobOptions = AppSettings.currentJobOptions()
        let builtIn = builtInTemplate
        let template = await Task.detached(priority: .utility) { () -> (file: SavedLocation?, text: String?)? in
            let file = selected?.opened()
            do { return (file, try builtIn.jobText(selectedPath: file?.url.path ?? "")) } catch { return nil }
        }.value
        guard let template else {
            activeProblems.insert(.customTemplateUnreadable)
            return
        }
        settings.updateTemplate(selected, to: template.file)
        let options = JobSettings(
            output: output, micLabel: micLabel,
            options: jobOptions, customTemplate: template.text)
        guard await recording.enqueue(in: queue, settings: options) else {
            activeProblems.insert(.recordingNotQueued)
            return
        }
    }

    // MARK: - 会議の見張りと録音

    func startWatching() {
        guard watcher == nil else { return }
        detector = MeetingDetector()
        phase = .watching
        Task { await notifier.requestPermission() }
        // 投げたままにする Task: 見張りはこのモデルが持ち、stopWatching() で取り消す。
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                // 終わりを確かめている間だけ、細かく見る。
                let confirmingEnd = await self?.poll() ?? false
                try? await Task.sleep(
                    for: confirmingEnd ? Tuning.meetingEndPollInterval : Tuning.meetingPollInterval,
                    tolerance: confirmingEnd ? .milliseconds(200) : .seconds(1))
            }
        }
    }

    func stopWatching() {
        watcher?.cancel()
        watcher = nil
        if case .watching = phase { phase = .idle }
    }

    /// 1 回分を見る。会議の終わりを確かめている途中なら true。
    private func poll() async -> Bool {
        guard session == nil || activeMeeting != nil else { return false }
        let snapshot = await SystemSnapshotProvider.snapshot()
        guard !Task.isCancelled else { return false }
        let now = ContinuousClock.now
        if let meeting = activeMeeting {
            switch endPolicy.check(meeting, in: snapshot, at: now) {
            case .ongoing:
                setConfirmingEnd(false, meeting: meeting, at: now)
                return false
            case .confirming:
                setConfirmingEnd(true, meeting: meeting, at: now)
                return true
            case .ended(let reason):
                detector.reset(handled: meeting.appID, at: now)
                await stopRecording(reason: reason.rawValue)
                return false
            }
        }
        guard session == nil, let meeting = detector.check(snapshot, at: now) else { return false }
        startRecording(
            RecordingTarget(
                audio: .application(meeting.pid), appID: meeting.appID,
                appName: SystemSnapshotProvider.appName(of: meeting.pid),
                meeting: meeting))
        return false
    }

    /// 終わりを確かめている間の表示と、途切れの記録。会議名は残さない。
    private func setConfirmingEnd(_ confirming: Bool, meeting: DetectedMeeting, at now: ContinuousClock.Instant) {
        guard confirming != (signalLostAt != nil) else { return }
        let app = meeting.appID
        if let lost = signalLostAt {
            let seconds = (now - lost) / .seconds(1)
            logger.notice(
                "meeting_signal_returned app=\(app, privacy: .public) seconds=\(seconds, format: .fixed(precision: 1), privacy: .public)"
            )
        } else {
            logger.notice("meeting_signal_lost app=\(app, privacy: .public)")
        }
        signalLostAt = confirming ? now : nil
        if case .recording(let name, _) = phase { phase = .recording(app: name, confirmingEnd: confirming) }
    }

    /// 録る相手。自動で見つけた会議なら `meeting` があり、会議が終わったら自動で止める。手動なら nil で、ユーザーが止める。
    struct RecordingTarget {
        var audio: ProcessSelection.Target
        var appID: String
        var appName: String
        var meeting: DetectedMeeting?
    }

    /// 録音中の仮の会議名。会議の内容から生成モデルが付けた名前に、議事録を作るときに替える。
    private static let provisionalTitle = "会議"

    /// メニューから手動で録る（会議でも、架空の会議を再生しているアプリでもよい）。
    func startManualRecording(_ candidate: SystemSnapshotProvider.Candidate) {
        // メニューを開いている間に、ブラウザの音声プロセスが切り替わることがある。
        guard let current = SystemSnapshotProvider.recordingCandidates().first(where: { $0.appID == candidate.appID })
        else {
            activeProblems.insert(.recordingNotStarted)
            return
        }
        // 議事録の完成を知らせるため。
        Task { await notifier.requestPermission() }
        startRecording(
            RecordingTarget(audio: current.target, appID: current.appID, appName: current.name, meeting: nil))
    }

    func startRecording(_ target: RecordingTarget) {
        guard session == nil else { return }
        guard #available(macOS 14.2, *) else {
            activeProblems.insert(.systemTooOld)
            return
        }
        let id = UUID()
        let start = Date()
        let title = Self.provisionalTitle
        let name = OutputNaming.basename(title: title, start: start, id: id)
        // 録音の部品を作る前に、再生と試聴を止める。作っている間に鳴り始めると、録音に入る。
        unfinishedRecordings.insert(id)
        soundsChanged()
        switch makeSession(
            NewRecording(
                id: id, directory: stagingDirectory, name: name, title: title, appName: target.appName,
                target: target.audio, startedAt: start))
        {
        case .success(let started): session = started
        case .failure(let error):
            finishedRecording(id)
            checkPermissions()
            activeProblems.insert(error == .permissionDenied ? .meetingAudioMissing : .recordingNotStarted)
            // 同じ会議で、失敗する録音を数秒ごとに繰り返さない。
            detector.suppressUntilEnd(target.appID)
            return
        }
        activeProblems.remove(.recordingNotStarted)
        activeMeeting = target.meeting
        recordingAppID = target.appID
        recordingID = id
        endPolicy = MeetingEndPolicy()
        signalLostAt = nil
        phase = .recording(app: target.appName, confirmingEnd: false)
        updateActivity()
        let automatic = target.meeting != nil
        if automatic { notifier.recordingStarted(id, appName: target.appName) }
        canDecline = automatic
        watchRecording(id)
        // 開始と終了は、あとから時刻を追えるよう残るログ（notice）にする。
        logger.notice(
            "recording_started app=\(target.appID, privacy: .public) automatic=\(automatic, privacy: .public)")
    }

    /// 取り消しの期限、相手の音、作り直しの打ち切りを見る。録音が終わったら `clearRecording()` が止める。
    private func watchRecording(_ id: UUID) {
        let deadline = Task { [weak self] in
            do { try await Task.sleep(for: Tuning.recordingDeclineWindow) } catch { return }
            self?.canDecline = false
            self?.notifier.withdraw(id)
        }
        let sound = Task { [weak self] in
            do {
                try await Task.sleep(for: Tuning.meetingAudioCheckDelay)
                while let self, let session = self.session {
                    if session.hasMeetingAudio {
                        self.activeProblems.remove(.meetingAudioMissing)
                        return
                    }
                    self.activeProblems.insert(.meetingAudioMissing)
                    try await Task.sleep(for: Tuning.meetingPollInterval, tolerance: .seconds(1))
                }
            } catch { return }
        }
        // 一度音が届いても、会議の途中の作り直し失敗は別に見る。
        let capture = Task { [weak self] in
            do {
                while let self, let session = self.session {
                    if session.meetingAudioCaptureLost {
                        self.activeProblems.insert(.meetingAudioRebuildFailed)
                    } else {
                        self.activeProblems.remove(.meetingAudioRebuildFailed)
                    }
                    if session.microphoneCaptureLost {
                        self.activeProblems.insert(.microphoneRebuildFailed)
                    } else {
                        self.activeProblems.remove(.microphoneRebuildFailed)
                    }
                    try await Task.sleep(for: Tuning.meetingPollInterval, tolerance: .seconds(1))
                }
            } catch { return }
        }
        recordingChecks = [deadline, sound, capture]
    }

    /// ファイルの仕上げと受け渡しも済んだ。止めていた再生は、自動では再開しない。
    private func finishedRecording(_ id: UUID) {
        unfinishedRecordings.remove(id)
        soundsChanged()
    }

    /// 録音が終わったときの状態の片付け。
    private func clearRecording() {
        for check in recordingChecks { check.cancel() }
        recordingChecks = []
        if let recordingID { notifier.withdraw(recordingID) }
        recordingID = nil
        recordingAppID = nil
        canDecline = false
        session = nil
        activeMeeting = nil
        signalLostAt = nil
        // 相手の音が届かなかった案内は、録音が終わっても許可を直すまで要るので残す。
        activeProblems.subtract([.meetingAudioRebuildFailed, .microphoneRebuildFailed])
        phase = watcher == nil ? .idle : .watching
    }

    /// 自動で始まった録音を断る。録った音は残さず、同じ会議は録り直さない。
    /// - Parameter id: 通知が指す録音。終わった録音の通知なら何もしない。メニューから断るときは nil。
    func declineRecording(_ id: UUID? = nil) async {
        guard let session, id == nil || id == recordingID else { return }
        // 期限を過ぎていたら、会議の録音を失わないよう、止めるだけにして残す。
        guard canDecline else {
            await stopRecording()
            return
        }
        if let recordingAppID { detector.suppressUntilEnd(recordingAppID) }
        let current = recordingID
        clearRecording()
        await Task.detached(priority: .userInitiated) { session.discard() }.value
        if let current { finishedRecording(current) }
        updateActivity()
        logger.notice("recording_declined")
    }

    /// 録音を止めて、順番待ちに入れる。`reason` はログに残す種類（メニューから止めたときは manual）。
    func stopRecording(reason: String = "manual") async {
        guard let session else { return }
        logger.notice("recording_stopping reason=\(reason, privacy: .public)")
        if session.hasMeetingAudio { activeProblems.remove(.meetingAudioMissing) }
        if reason == "manual", let recordingAppID { detector.suppressUntilEnd(recordingAppID) }
        let current = recordingID
        clearRecording()
        let finished = await Task.detached(priority: .userInitiated) { session.finish(at: Date()) }.value
        await enqueue(finished)
        if let current { finishedRecording(current) }
        updateActivity()
        logger.notice("recording_stopped")
    }

    // MARK: - スリープ・許可・App Nap

    private func observeWake() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // 復帰したら両方を作り直す。スリープの間は 0 で埋まる（600 秒まで）。
            // 会議アプリがつなぎ直す間に止めないよう、終わりの判定もはじめからにする（音が戻るまでは 15 秒待つ）。
            MainActor.assumeIsolated {
                self?.session?.restartCaptures()
                self?.endPolicy = MeetingEndPolicy()
            }
        }
    }

    enum PermissionState { case granted, undecided, denied }

    /// 録音に足りない許可の名前。マイクは、まだ聞いていないだけなら録音の開始時に macOS が尋ねるので含めない。
    var missingPermissions: [String] {
        microphonePermission == .denied ? ["マイク"] : []
    }

    var permissionProblem: String? {
        missingPermissions.isEmpty ? nil : missingPermissions.joined(separator: "と") + "の許可が必要です"
    }

    func checkPermissions() {
        let microphone: PermissionState =
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: .granted
            case .notDetermined: .undecided
            default: .denied
            }
        if microphone != microphonePermission { microphonePermission = microphone }
    }

    /// 設定の画面のボタンから呼ぶ。まだ聞いていなければ macOS の確認を出し、決まっていればシステム設定を開く。
    func requestMicrophonePermission() {
        guard microphonePermission == .undecided else {
            openPrivacySettings("Privacy_Microphone")
            return
        }
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            checkPermissions()
        }
    }

    /// 相手の音を録る許可（システムオーディオ録音）。macOS は、許可の状態を録音の前に確かめる方法を用意していない。
    func openSystemAudioSettings() { openPrivacySettings("Privacy_AudioCapture") }

    func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func openPrivacySettings(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// 許可を確かめ直す。手動の録音候補は、自動録音がオフでもメニューを開くたびに更新する。
    private func observeMenuAndActivation() {
        menuObservers = [NSApplication.didBecomeActiveNotification, NSMenu.didBeginTrackingNotification].map {
            let menu = $0 == NSMenu.didBeginTrackingNotification
            return NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if menu, self.session == nil {
                        self.recordingCandidates = SystemSnapshotProvider.recordingCandidates()
                    }
                    self.checkPermissions()
                    Task { await self.notifier.refresh() }
                }
            }
        }
    }

    /// 録音中と処理中は、App Nap とスリープを防ぐ。
    private func updateActivity() {
        let needed = session != nil || monitor.busy
        if needed, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "録音または議事録の処理")
        } else if !needed, let token = activity {
            ProcessInfo.processInfo.endActivity(token)
            activity = nil
        }
    }
}

extension AppModel {
    /// これから始める録音。
    nonisolated struct NewRecording {
        var id: UUID
        var directory: URL
        var name: String
        var title: String
        var appName: String
        var target: ProcessSelection.Target
        var startedAt: Date
    }

    typealias MakeSession = @MainActor (NewRecording) -> Result<any RecordingControl, CaptureError>

    static func makeSession(_ new: NewRecording) -> Result<any RecordingControl, CaptureError> {
        // 古い macOS の案内は、呼ぶ前に startRecording が出す。
        guard #available(macOS 14.2, *) else { return .failure(.unsupportedFormat) }
        do throws(CaptureError) {
            return .success(
                try RecordingSessionControl(
                    id: new.id, directory: new.directory, name: new.name, title: new.title, appName: new.appName,
                    target: new.target, startedAt: new.startedAt))
        } catch { return .failure(error) }
    }
}

/// 録音の操作（テストで差し替えられるよう、境目にする）。
nonisolated protocol RecordingControl: Sendable {
    /// 相手の音が一度でも届いたか。
    var hasMeetingAudio: Bool { get }
    /// 相手側の作り直しを打ち切ったままか。
    var meetingAudioCaptureLost: Bool { get }
    /// マイクの作り直しを打ち切ったままか。
    var microphoneCaptureLost: Bool { get }
    func restartCaptures()
    func finish(at date: Date) -> FinishedRecording
    /// 止めて、録った音を残さない。
    func discard()
}

@available(macOS 14.2, *)
nonisolated struct RecordingSessionControl: RecordingControl {
    private let session: RecordingSession

    init(
        id: UUID, directory: URL, name: String, title: String, appName: String, target: ProcessSelection.Target,
        startedAt: Date
    )
        throws(CaptureError)
    {
        session = try RecordingSession(
            id: id, directory: directory, name: name, title: title, appName: appName, target: target,
            startedAt: startedAt)
    }

    func restartCaptures() { session.restartCaptures() }
    func finish(at date: Date) -> FinishedRecording { session.stop(at: date) }
    var hasMeetingAudio: Bool { session.hasMeetingAudio }
    var meetingAudioCaptureLost: Bool { session.meetingAudioCaptureLost }
    var microphoneCaptureLost: Bool { session.microphoneCaptureLost }
    func discard() { session.discard() }
}
