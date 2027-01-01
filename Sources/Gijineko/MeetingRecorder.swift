import Foundation
import MinutesAudio
import MinutesCore
import MinutesPipeline
import MinutesRuntime
import Observation
import os

/// 会議の見張りと、録音の開始・停止・取り消し、落ちた録音の拾い直し。
/// 録った音の行き先（設定と順番待ち）と、ほかの音を止める操作は `AppModel` がつなぐ。
@Observable
final class MeetingRecorder {
    enum Phase: Equatable {
        case idle
        case watching
        /// `app` は録っているアプリの表示名（会議名は画面に出さない）。
        /// `confirmingEnd` は、会議の手がかりが消えて、終わったかを確かめている間だけ true。
        case recording(app: String, confirmingEnd: Bool)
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

    // MARK: 画面に出す値

    private(set) var phase: Phase = .idle
    /// 自動で始めた録音を、取り消して破棄できる間だけ true。
    private(set) var canDecline = false
    /// 手動で録れるアプリ。初めて読み終えるまでは空。
    private(set) var candidates: [SystemSnapshotProvider.Candidate] = []
    /// 録音の問題。順番待ちと設定の問題は `AppModel` が持つ。
    private(set) var problems: Set<AppProblem> = []

    // MARK: アプリとのつなぎ

    /// 録音を、今の設定で順番待ちに入れる。
    @ObservationIgnored var enqueue: @MainActor (FinishedRecording) async -> Void = { _ in }
    /// `unfinished` が変わった。録音の部品を作る前にも呼ぶ。
    @ObservationIgnored var soundsChanged: () -> Void = {}
    /// 録音が始まったか、仕上げと受け渡しまで済んだ。
    @ObservationIgnored var activityChanged: () -> Void = {}
    /// 録音を始められなかった。
    @ObservationIgnored var startFailed: () -> Void = {}
    /// 手動で録れるアプリを読む。テストで差し替える。
    @ObservationIgnored var readCandidates: @concurrent @Sendable () async -> [SystemSnapshotProvider.Candidate] = {
        SystemSnapshotProvider.recordingCandidates()
    }
    /// 作業フォルダのあるディスクの空き容量。読めなければ nil。テストで差し替える。
    @ObservationIgnored var readFreeSpace: @concurrent @Sendable (URL) async -> Int64? = { folder in
        // URL は一度読んだ値を覚えていて、録音の途中で減っても初めの値を返す。毎回忘れさせてから読む。
        var folder = folder
        folder.removeAllCachedResourceValues()
        guard
            let volume = try? folder.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        else { return nil }
        // 空きを作るために macOS が消せる分も数える。数えられないディスクでは 0 になるので、ただの空きを使う。
        if let usable = volume.volumeAvailableCapacityForImportantUsage, usable > 0 { return usable }
        return volume.volumeAvailableCapacity.map(Int64.init)
    }

    // MARK: 録音の状態

    /// 準備を始めてから、順番待ちに入れるか破棄し終えるまでの録音。この間は、ほかの音を出さない（録音に混ざるため）。
    /// 前の録音の仕上げの間に次の録音が始まることがあるので、集合で持つ。
    @ObservationIgnored private(set) var unfinished: Set<UUID> = []
    @ObservationIgnored private var session: (any RecordingControl)?
    @ObservationIgnored private var recordingID: UUID?
    @ObservationIgnored private var recordingAppID: String?
    /// 録音を始めたあとの見守り（取り消しの期限と、相手の音が届いているか）。
    @ObservationIgnored private var recordingChecks: [Task<Void, Never>] = []

    // MARK: 見張りの状態

    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var detector = MeetingDetector()
    @ObservationIgnored private var endPolicy = MeetingEndPolicy()
    @ObservationIgnored private var activeMeeting: DetectedMeeting?
    /// 会議の手がかりが消えた時刻。途切れの長さをログに残すために使う。
    @ObservationIgnored private var signalLostAt: ContinuousClock.Instant?
    @ObservationIgnored private var candidatesRefresh: Task<Void, Never>?
    @ObservationIgnored private var recoveryRetry: Task<Void, Never>?

    private let directory: URL
    private let notifier: RecordingNotifier
    private let makeSession: MakeSession
    private let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "app")

    /// - Parameter directory: 録音中と処理待ちの音声を置く作業フォルダ。
    init(directory: URL, notifier: RecordingNotifier, makeSession: @escaping MakeSession) {
        self.directory = directory
        self.notifier = notifier
        self.makeSession = makeSession
    }

    var isRecording: Bool { session != nil }

    /// 起動したときと、メニューを開くたびに呼ぶ。録音中は候補を出さない。
    /// 読むのに 10 ミリ秒ほど（起動して初めては約 0.1 秒）かかるので、メニューを待たせない。
    /// 候補はメニューの一段下に出るので、そこを開くまでに新しい一覧へ替わる。
    func refreshCandidates() {
        guard session == nil else { return }
        // 投げたままにする Task: この型が持ち、読み直すときに取り消す。先に始めた古い一覧で上書きしない。
        candidatesRefresh?.cancel()
        candidatesRefresh = Task { [weak self, readCandidates] in
            let found = await readCandidates()
            guard let self, !Task.isCancelled else { return }
            // 開いているメニューを、同じ中身で作り直さない。
            if found != self.candidates { self.candidates = found }
        }
    }

    /// 復帰したら両方を作り直す。短いスリープの間は 0 で埋まり、長いスリープは両方から省かれる（`RecordingClock`）。
    /// 会議アプリがつなぎ直す間に止めないよう、終わりの判定もはじめからにする（音が戻るまでは 15 秒待つ）。
    func systemDidWake() {
        session?.restartCaptures()
        endPolicy = MeetingEndPolicy()
    }

    // MARK: - 会議の見張り

    func startWatching() {
        guard watcher == nil else { return }
        detector = MeetingDetector()
        phase = .watching
        Task { await notifier.requestPermission() }
        // 投げたままにする Task: 見張りはこの型が持ち、stopWatching() で取り消す。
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

    // MARK: - 録音

    /// メニューから手動で録る（会議でも、架空の会議を再生しているアプリでもよい）。
    func startManualRecording(_ candidate: SystemSnapshotProvider.Candidate) {
        // メニューを開いている間に、ブラウザの音声プロセスが切り替わることがある。
        // ここは同期のまま読む。待つ間に自動の録音や別の候補の録音が始まると、選んだ相手を録れない。
        // このあと録音の部品を作るのもメインなので、ここだけ外に出しても得るものは小さい。
        guard let current = SystemSnapshotProvider.recordingCandidates().first(where: { $0.appID == candidate.appID })
        else {
            problems.insert(.recordingNotStarted)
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
            problems.insert(.systemTooOld)
            return
        }
        let id = UUID()
        let start = Date()
        let title = Self.provisionalTitle
        let name = OutputNaming.basename(title: title, start: start, id: id)
        // 録音の部品を作る前に、再生と試聴を止める。作っている間に鳴り始めると、録音に入る。
        unfinished.insert(id)
        soundsChanged()
        switch makeSession(
            NewRecording(
                id: id, directory: directory, name: name, title: title, appName: target.appName,
                target: target.audio, startedAt: start))
        {
        case .success(let started): session = started
        case .failure(let error):
            // 案内は 1 つにまとめるので、どこで失敗したかはログに残す。
            logger.error("recording_start_failed reason=\(String(describing: error), privacy: .public)")
            finishedRecording(id)
            startFailed()
            problems.insert(error == .permissionDenied ? .meetingAudioMissing : .recordingNotStarted)
            // 同じ会議で、失敗する録音を数秒ごとに繰り返さない。
            detector.suppressUntilEnd(target.appID)
            return
        }
        problems.remove(.recordingNotStarted)
        activeMeeting = target.meeting
        recordingAppID = target.appID
        recordingID = id
        endPolicy = MeetingEndPolicy()
        signalLostAt = nil
        phase = .recording(app: target.appName, confirmingEnd: false)
        activityChanged()
        let automatic = target.meeting != nil
        if automatic { notifier.recordingStarted(id, appName: target.appName) }
        canDecline = automatic
        watchRecording(id)
        // 開始と終了は、あとから時刻を追えるよう残るログ（notice）にする。
        logger.notice(
            "recording_started app=\(target.appID, privacy: .public) automatic=\(automatic, privacy: .public)")
    }

    /// 取り消しの期限、相手の音、取り込みと書き込みの失敗、空き容量を見る。録音が終わったら `clearRecording()` が止める。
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
                    let heard = session.hasMeetingAudio
                    self.setProblem(.meetingAudioMissing, !heard)
                    if heard { return }
                    try await Task.sleep(for: Tuning.meetingPollInterval, tolerance: .seconds(1))
                }
            } catch { return }
        }
        // 一度音が届いても、会議の途中の作り直し失敗は別に見る。
        let capture = Task { [weak self] in
            do {
                while let self, let session = self.session {
                    self.checkCaptures()
                    await Self.includeNewSources(in: session)
                    try await Task.sleep(for: Tuning.meetingPollInterval, tolerance: .seconds(1))
                }
            } catch { return }
        }
        let storage = Task { [weak self] in
            do {
                while let self, self.session != nil {
                    await self.checkFreeSpace()
                    try await Task.sleep(for: Tuning.freeSpaceCheckInterval, tolerance: .seconds(5))
                }
            } catch { return }
        }
        recordingChecks = [deadline, sound, capture, storage]
    }

    /// 取り込みと書き込みの今の様子を、メニューの案内に合わせる。
    func checkCaptures() {
        guard let session else { return }
        setProblem(.meetingAudioRebuildFailed, session.meetingAudioCaptureLost)
        setProblem(.microphoneRebuildFailed, session.microphoneCaptureLost)
        setProblem(.recordingNotSaved, session.isFailingToSave)
    }

    @concurrent private static func includeNewSources(in session: any RecordingControl) async {
        session.includeNewSources()
    }

    private func checkFreeSpace() async {
        let free = await readFreeSpace(directory)
        guard !Task.isCancelled else { return }
        setProblem(.storageLow, free.map { $0 < Tuning.recordingFreeSpace } ?? false)
    }

    /// 変わるときだけ書く。同じ中身でも書くと変更の知らせが出て、開いているメニューが作り直される。
    private func setProblem(_ problem: AppProblem, _ isActive: Bool) {
        guard problems.contains(problem) != isActive else { return }
        if isActive { problems.insert(problem) } else { problems.remove(problem) }
    }

    /// ファイルの仕上げと受け渡しも済んだ。止めていた再生は、自動では再開しない。
    private func finishedRecording(_ id: UUID) {
        unfinished.remove(id)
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
        problems.subtract([.meetingAudioRebuildFailed, .microphoneRebuildFailed, .recordingNotSaved, .storageLow])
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
        activityChanged()
        logger.notice("recording_declined")
    }

    /// 録音を止めて、順番待ちに入れる。`reason` はログに残す種類（メニューから止めたときは manual）。
    func stopRecording(reason: String = "manual") async {
        guard let session else { return }
        logger.notice("recording_stopping reason=\(reason, privacy: .public)")
        if session.hasMeetingAudio { problems.remove(.meetingAudioMissing) }
        if reason == "manual", let recordingAppID { detector.suppressUntilEnd(recordingAppID) }
        let current = recordingID
        clearRecording()
        let finished = await Task.detached(priority: .userInitiated) { session.finish(at: Date()) }.value
        await enqueue(finished)
        if let current { finishedRecording(current) }
        activityChanged()
        logger.notice("recording_stopped")
    }

    // MARK: - 拾い直し

    /// 落ちた録音を拾い直して、順番待ちに入れる。
    func recoverRecordings() async {
        let directory = directory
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
}

// MARK: - 録音の部品

extension MeetingRecorder {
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
    /// 録音をディスクに書けていないか。
    var isFailingToSave: Bool { get }
    func restartCaptures()
    /// 途中で音を出し始めたプロセスも録る。
    func includeNewSources()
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
    var isFailingToSave: Bool { session.isFailingToSave }
    func includeNewSources() { session.includeNewSources() }
    func discard() { session.discard() }
}
