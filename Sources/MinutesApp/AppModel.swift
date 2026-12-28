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

    let settings = AppSettings()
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
    private(set) var screenRecordingPermission = PermissionState.undecided

    private var queue: JobQueue?
    @ObservationIgnored private var started = false
    private var watcher: Task<Void, Never>?
    private var recoveryRetry: Task<Void, Never>?
    private var eventsTask: Task<Void, Never>?
    private var session: (any RecordingControl)?
    private var detector = MeetingDetector(watched: [])
    private var endPolicy = MeetingEndPolicy()
    private var activeMeeting: DetectedMeeting?
    private var recordingApp: MeetingApp?
    /// 会議の手がかりが消えた時刻。途切れの長さをログに残すために使う。
    private var signalLostAt: ContinuousClock.Instant?
    private var activity: (any NSObjectProtocol)?
    private var wakeObserver: (any NSObjectProtocol)?
    private var permissionObservers: [any NSObjectProtocol] = []
    private let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "app")
    let naming = NamingWindowController()

    private var dataDirectory: URL { AppIdentity.defaultDataDirectory() }
    /// 用語集（画面で編集し、議事録を作るたびに読む）。
    let glossary = PipelineConfiguration.glossary(in: AppIdentity.defaultDataDirectory())
    private let builtInTemplate: BuiltInTemplate
    /// 内蔵テンプレートの編集画面の状態。
    let templateEditor: TemplateEditor
    /// 名前を付けた人の声。名前付けの候補と設定画面での編集に使う。
    let speakers = PipelineConfiguration.speakers(in: AppIdentity.defaultDataDirectory())
    private var stagingDirectory: URL { dataDirectory.appendingPathComponent("recordings-staging", isDirectory: true) }

    init() {
        let template = PipelineConfiguration.builtInTemplate(in: AppIdentity.defaultDataDirectory())
        builtInTemplate = template
        templateEditor = TemplateEditor(store: template)
    }

    /// 起動したときに 1 回呼ぶ（アイコンが変わって呼び直されても、2 回目からは何もしない）。
    func start() {
        guard !started else { return }
        started = true
        Composition.enableOfflineMode()
        // 常駐アプリなので、macOS に終了させない。
        ProcessInfo.processInfo.disableAutomaticTermination("MinutesApp stays resident")
        observeMemoryPressure()
        checkPermissions()
        configurePipeline()
        // MenuBarExtra の表示時に呼ばれる。会議や出力先の情報は記録しない。
        let ready = queue != nil
        let problems = missingPermissions.count
        logger.notice(
            "menu_bar_started pipeline=\(ready, privacy: .public) permissionIssues=\(problems, privacy: .public)")
        observeWake()
        observePermissionChanges()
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
            return "モデルを取り込みました。処理が終わってからアプリを再起動してください。"
        }
        configurePipeline()
        return queue == nil
            ? "モデルを取り込みました。" + (problems.first.map { $0.message + "。" } ?? "") : "モデルを取り込みました。処理を開始できます。"
    }

    // MARK: - 順番待ち

    /// 出力フォルダとテンプレートから、部品を組み立てる。設定が変わったら呼び直す。
    func configurePipeline() {
        guard queue == nil else { return }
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
        let queue = JobQueue(
            fileURL: dataDirectory.appendingPathComponent("jobs.json"), runner: JobRunner(dependencies: dependencies))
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
            results.add(FinishedMeeting(report: report, recordings: recordings))
        case .storageFailure:
            activeProblems.insert(.queueNotSaved)
        case .changed:
            if monitor.busy, results.latest != nil { results.processingStarted() }
        }
    }

    /// 終わった会議の議事録・文字起こし・録音を開く。失敗と警告は、開いたらメニューから消す。
    func open(_ meeting: FinishedMeeting) {
        if meeting.needsAttention { results.resolve(meeting.id) }
        switch meeting.outcome {
        case .minutes(let url), .transcriptOnly(let url, _):
            guard FileManager.default.fileExists(atPath: url.path) else {
                results.resolve(meeting.id)
                showMissingOutput()
                return
            }
            // 開くアプリが決まっていない形式なら、Finder で場所を見せる。
            if !NSWorkspace.shared.open(url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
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
        detector = MeetingDetector(watched: settings.watchedApps)
        phase = .watching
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
                detector.reset(handled: meeting.app, at: now)
                await stopRecording(reason: reason.rawValue)
                return false
            }
        }
        guard session == nil, var meeting = detector.check(snapshot, at: now) else { return false }
        meeting.title = MeetingDetector.title(for: meeting.app, windows: await SystemSnapshotProvider.windows())
        guard !Task.isCancelled, session == nil else { return false }
        startRecording(meeting)
        return false
    }

    /// 終わりを確かめている間の表示と、途切れの記録。会議名は残さない。
    private func setConfirmingEnd(_ confirming: Bool, meeting: DetectedMeeting, at now: ContinuousClock.Instant) {
        guard confirming != (signalLostAt != nil) else { return }
        let app = meeting.app.rawValue
        if let lost = signalLostAt {
            let seconds = (now - lost) / .seconds(1)
            logger.notice(
                "meeting_signal_returned app=\(app, privacy: .public) seconds=\(seconds, format: .fixed(precision: 1), privacy: .public)"
            )
        } else {
            logger.notice("meeting_signal_lost app=\(app, privacy: .public)")
        }
        signalLostAt = confirming ? now : nil
        phase = .recording(app: meeting.app.shortName, confirmingEnd: confirming)
    }

    /// 録る相手。自動で見つけた会議なら `meeting` があり、会議が終わったら自動で止める。手動なら nil で、ユーザーが止める。
    struct RecordingTarget {
        var pid: pid_t
        var title: String
        var appName: String
        var meeting: DetectedMeeting?
    }

    /// 自動の検知で見つけた会議を録る。
    func startRecording(_ meeting: DetectedMeeting) {
        startRecording(
            RecordingTarget(pid: meeting.pid, title: meeting.title, appName: meeting.app.rawValue, meeting: meeting))
    }

    /// メニューから手動で録る（会議アプリでも、架空の会議を再生しているアプリでもよい）。
    func startManualRecording(pid: pid_t, appName: String) {
        startRecording(RecordingTarget(pid: pid, title: "\(appName) Call", appName: appName, meeting: nil))
    }

    private func startRecording(_ target: RecordingTarget) {
        guard session == nil else { return }
        guard #available(macOS 14.2, *) else {
            activeProblems.insert(.systemTooOld)
            return
        }
        let id = UUID()
        let start = Date()
        let name = OutputNaming.basename(title: target.title, start: start, id: id)
        do throws(CaptureError) {
            session = try RecordingSessionControl(
                id: id, directory: stagingDirectory, name: name, title: target.title, appName: target.appName,
                rootPID: target.pid, startedAt: start)
        } catch {
            checkPermissions()
            // 許可が足りないときは、許可の案内だけを出す。
            if error != .permissionDenied || missingPermissions.isEmpty { activeProblems.insert(.recordingNotStarted) }
            return
        }
        activeProblems.remove(.recordingNotStarted)
        activeMeeting = target.meeting
        let bundle = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier
        recordingApp = target.meeting?.app ?? MeetingApp.allCases.first { $0.bundleID == bundle }
        endPolicy = MeetingEndPolicy()
        signalLostAt = nil
        phase = .recording(app: recordingApp?.shortName ?? target.appName, confirmingEnd: false)
        updateActivity()
        // 開始と終了は、あとから時刻を追えるよう残るログ（notice）にする。
        logger.notice(
            "recording_started app=\(target.appName, privacy: .public) automatic=\(target.meeting != nil, privacy: .public)"
        )
    }

    /// 録音を止めて、順番待ちに入れる。`reason` はログに残す種類（メニューから止めたときは manual）。
    func stopRecording(reason: String = "manual") async {
        guard let session else { return }
        logger.notice("recording_stopping reason=\(reason, privacy: .public)")
        if reason == "manual", let recordingApp {
            detector.suppressUntilEnd(recordingApp)
        }
        recordingApp = nil
        self.session = nil
        activeMeeting = nil
        signalLostAt = nil
        phase = watcher == nil ? .idle : .watching
        let finished = await Task.detached(priority: .userInitiated) { session.finish(at: Date()) }.value
        await enqueue(finished)
        updateActivity()
        logger.notice("recording_stopped")
    }

    /// 手動で録れるアプリ。会議アプリ（動いているもの）と、今音を出しているほかのアプリ（架空の会議の再生などの試験用）。
    func manualRecordingCandidates() -> [(pid: pid_t, name: String)] {
        let bundles = MeetingApp.allCases.map(\.bundleID)
        var candidates: [(pid: pid_t, name: String)] = bundles.compactMap { bundleID in
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
                return nil
            }
            return (app.processIdentifier, app.localizedName ?? bundleID)
        }
        let own = ProcessInfo.processInfo.processIdentifier
        for pid in SystemSnapshotProvider.audioOutputPIDs()
        where pid != own && !candidates.contains(where: { $0.pid == pid }) {
            guard let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular else {
                continue
            }
            candidates.append((pid, app.localizedName ?? "pid \(pid)"))
        }
        return candidates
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
        (microphonePermission == .denied ? ["マイク"] : []) + (screenRecordingPermission == .denied ? ["画面収録"] : [])
    }

    var permissionProblem: String? {
        missingPermissions.isEmpty ? nil : missingPermissions.joined(separator: "と") + "の許可が必要です"
    }

    /// 画面収録は、許可しても開き直すまで反映されないことがある。
    var relaunchHint: String? {
        screenRecordingPermission == .denied ? "画面収録を許可したあと、\(AppIdentity.displayName) を開き直してください" : nil
    }

    /// 録音中（止めたあとの保存を含む）、処理中、モデルの作業中は開き直さない。
    var canRelaunch: Bool { session == nil && activity == nil && !monitor.busy && !modelSettings.working }

    /// 開き直しを始められなければ false。
    func relaunch() -> Bool {
        guard canRelaunch else { return false }
        do {
            try AppRelauncher.schedule(app: Bundle.main.bundleURL)
        } catch {
            return false
        }
        NSApplication.shared.terminate(nil)
        return true
    }

    func checkPermissions() {
        let microphone: PermissionState =
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: .granted
            case .notDetermined: .undecided
            default: .denied
            }
        // 画面収録は、まだ聞いていないのか断ったのかを macOS が教えない。
        let screen: PermissionState = CGPreflightScreenCaptureAccess() ? .granted : .denied
        if microphone != microphonePermission { microphonePermission = microphone }
        if screen != screenRecordingPermission { screenRecordingPermission = screen }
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

    func requestScreenRecordingPermission() {
        // 一度も求めていないアプリは、システム設定の一覧に出ない。
        guard !CGRequestScreenCaptureAccess() else {
            checkPermissions()
            return
        }
        openPrivacySettings("Privacy_ScreenCapture")
    }

    private func openPrivacySettings(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// システム設定から戻ったときと、メニューを開いたときに確かめ直す。
    private func observePermissionChanges() {
        permissionObservers = [NSApplication.didBecomeActiveNotification, NSMenu.didBeginTrackingNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkPermissions() }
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

extension MeetingApp {
    /// メニューと設定に出す短い名前。
    var shortName: String {
        switch self {
        case .teams: "Teams"
        case .zoom: "Zoom"
        case .slack: "Slack"
        }
    }
}

/// 録音の操作（テストで差し替えられるよう、境目にする）。
nonisolated protocol RecordingControl: Sendable {
    func restartCaptures()
    func finish(at date: Date) -> FinishedRecording
}

@available(macOS 14.2, *)
nonisolated struct RecordingSessionControl: RecordingControl {
    private let session: RecordingSession

    init(id: UUID, directory: URL, name: String, title: String, appName: String, rootPID: pid_t, startedAt: Date)
        throws(CaptureError)
    {
        session = try RecordingSession(
            id: id, directory: directory, name: name, title: title, appName: appName, rootPID: rootPID,
            startedAt: startedAt)
    }

    func restartCaptures() { session.restartCaptures() }
    func finish(at date: Date) -> FinishedRecording { session.stop(at: date) }
}
