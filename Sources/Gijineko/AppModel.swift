import AVFoundation
import AppKit
import Dispatch
import MinutesCore
import MinutesPipeline
import MinutesRuntime
import Observation
import os

/// 画面の状態と、部品のつなぎ。部品を組み立てるのはここだけ。
@Observable
final class AppModel {
    let settings: AppSettings
    let modelSettings = ModelSettings()
    private(set) var pendingNaming: [AnalyzedJob] = []
    private(set) var underMemoryPressure = false
    @ObservationIgnored private var memoryEvents: (any DispatchSourceMemoryPressure)?
    /// 直すまでメニューに残す、設定と順番待ちの問題。録音の問題は `recorder` が持つ。
    private var activeProblems: Set<AppProblem> = []
    var problems: [AppProblem] {
        let active = activeProblems.union(recorder.problems)
        return AppProblem.allCases.filter(active.contains)
    }
    /// 終わった会議の結果。
    private(set) var results = MeetingResults()
    /// 議事録の処理の進み具合（メニューとアイコン）。
    let monitor = ProcessingMonitor()
    private(set) var microphonePermission = PermissionState.undecided

    private var queue: JobQueue?
    @ObservationIgnored private var started = false
    private var eventsTask: Task<Void, Never>?
    /// 会議の見張りと録音。
    private let recorder: MeetingRecorder
    let notifier = RecordingNotifier()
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
    /// 用語集（画面で編集し、議事録を作るたびに読む）。
    let glossary: GlossaryStore
    private let builtInTemplate: BuiltInTemplate
    /// 標準テンプレートの編集画面の状態。
    let templateEditor: TemplateEditor
    /// 名前を付けた人の声。名前付けの候補と設定画面での編集に使う。
    let speakers: SpeakerStore
    private var jobsFile: URL { dataDirectory.appendingPathComponent("jobs.json") }

    typealias NewRecording = MeetingRecorder.NewRecording
    typealias MakeSession = MeetingRecorder.MakeSession

    /// 引数はテストで差し替える。
    init(
        settings: AppSettings = AppSettings(), dataDirectory: URL = AppIdentity.defaultDataDirectory(),
        makeSession: @escaping MakeSession = MeetingRecorder.makeSession
    ) {
        self.settings = settings
        self.dataDirectory = dataDirectory
        PipelineConfiguration.renameFormerDataFiles(in: dataDirectory)
        recorder = MeetingRecorder(
            directory: dataDirectory.appendingPathComponent("recordings-staging", isDirectory: true),
            notifier: notifier, makeSession: makeSession)
        glossary = PipelineConfiguration.glossary(in: dataDirectory)
        speakers = PipelineConfiguration.speakers(in: dataDirectory)
        let template = PipelineConfiguration.builtInTemplate(in: dataDirectory)
        builtInTemplate = template
        templateEditor = TemplateEditor(store: template)
        connectRecorder()
        connectLibrary()
    }

    /// 録音と、順番待ち・再生・スリープの防止・許可の表示のつなぎ。
    private func connectRecorder() {
        recorder.enqueue = { [weak self] in await self?.enqueue($0) }
        recorder.soundsChanged = { [weak self] in self?.soundsChanged() }
        recorder.activityChanged = { [weak self] in self?.updateActivity() }
        recorder.startFailed = { [weak self] in self?.checkPermissions() }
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
        return jobs.adding(recorder.unfinished)
    }

    private func soundsChanged() {
        let recording = !recorder.unfinished.isEmpty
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
        recorder.refreshCandidates()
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
            await MainActor.run { self?.recorder.isRecording ?? false }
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
            await self?.recorder.recoverRecordings()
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

    /// 録音を、今の設定で順番待ちに入れる。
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

    var phase: MeetingRecorder.Phase { recorder.phase }
    var canDecline: Bool { recorder.canDecline }
    var recordingCandidates: [SystemSnapshotProvider.Candidate] { recorder.candidates }

    func startWatching() { recorder.startWatching() }
    func stopWatching() { recorder.stopWatching() }
    func startManualRecording(_ candidate: SystemSnapshotProvider.Candidate) {
        recorder.startManualRecording(candidate)
    }
    func startRecording(_ target: MeetingRecorder.RecordingTarget) { recorder.startRecording(target) }
    func declineRecording(_ id: UUID? = nil) async { await recorder.declineRecording(id) }
    func stopRecording() async { await recorder.stopRecording() }

    // MARK: - スリープ・許可・App Nap

    private func observeWake() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recorder.systemDidWake() }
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
                    if menu { self.recorder.refreshCandidates() }
                    self.checkPermissions()
                    Task { await self.notifier.refresh() }
                }
            }
        }
    }

    /// 録音中と処理中は、App Nap とスリープを防ぐ。
    private func updateActivity() {
        let needed = recorder.isRecording || monitor.busy
        if needed, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "録音または議事録の処理")
        } else if !needed, let token = activity {
            ProcessInfo.processInfo.endActivity(token)
            activity = nil
        }
    }
}
