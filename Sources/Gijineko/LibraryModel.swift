import AppKit
import MinutesCore
import MinutesPipeline
import Observation
import os

/// 保存先のファイル操作を、画面を止めずに順番に行う。
nonisolated enum LibraryIO {
    private static let queue = DispatchQueue(label: "library-io", qos: .userInitiated)

    static func run<T: Sendable>(_ body: @escaping @Sendable (_ isCancelled: () -> Bool) throws -> T) async throws -> T
    {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try body { cancelled.withLock { $0 } } }) }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}

/// 議事録か文字起こしを表示できない理由。
nonisolated enum DocumentProblem: Equatable {
    case missing, noPermission, unreadable

    init(_ url: URL) {
        let files = FileManager.default
        self =
            !files.fileExists(atPath: url.path)
            ? .missing : files.isReadableFile(atPath: url.path) ? .unreadable : .noPermission
    }

    var message: String {
        switch self {
        case .missing: "ファイルが見つかりません。移動または削除された可能性があります。"
        case .noPermission: "ファイルを開く権限がありません。"
        case .unreadable: "UTF-8 のテキストとして読めません。"
        }
    }
}

/// 「議事録と録音」のウインドウの状態。開いている間だけ中身を持つ。
@Observable
final class LibraryModel {
    /// 実際のファイルとのつなぎ。テストで差し替える。
    struct Environment {
        var scan: @concurrent @Sendable (URL) async throws -> LibrarySnapshot = { root in
            try await LibraryIO.run { try MeetingLibrary(root: root).scan(isCancelled: $0) }
        }
        var lookup: @concurrent @Sendable (URL, String) async -> SavedMeeting? = { root, name in
            (try? await LibraryIO.run { _ in MeetingLibrary(root: root).meeting(named: name) }) ?? nil
        }
        var read: @concurrent @Sendable (URL, MeetingFileKind) async -> MinutesPreview? = MinutesPreview.read
        var plan: @concurrent @Sendable (URL, TrashKind, String) async -> Result<TrashPlan, TrashRefusal> = {
            root, kind, name in
            let result = try? await LibraryIO.run { _ in
                Result { () throws(TrashRefusal) in
                    try MeetingTrash(library: MeetingLibrary(root: root)).plan(kind, name: name)
                }
            }
            return result ?? .failure(.failed)
        }
        var execute: @concurrent @Sendable (URL, TrashPlan) async -> TrashOutcome? = { root, plan in
            try? await LibraryIO.run { _ in MeetingTrash(library: MeetingLibrary(root: root)).execute(plan) }
        }
        var refreshDelay = Tuning.libraryRefreshDelay
    }

    enum Listing: Equatable {
        case idle, loading, ready
        /// 保存先が未設定。
        case notChosen
        case failed(LibraryProblem)
    }

    enum Document {
        case none, loading
        case text(PreviewDocument)
        /// 読める文書が無く、録音だけが残っている。
        case audioOnly
        case failed(DocumentProblem)
    }

    /// 右側に出している会議。
    private struct Shown {
        /// 開いた文書の場所。
        var url: URL?
        /// 名前を読み取れない文書（利用者が改名したものなど）では nil。
        var location: (root: URL, name: String)?
        /// 調べ終えるまで nil。
        var meeting: SavedMeeting?
        /// 今の保存先の会議か。以前の保存先のものは、見るだけにする。
        var isCurrent: Bool
    }

    struct Message: Equatable {
        var text: String
        var isProblem = false
        /// 「Finderに表示」で見せるもの。
        var reveals: [MeetingFileKind] = []
    }

    // MARK: 一覧

    private(set) var listing: Listing = .idle
    private(set) var snapshot = LibrarySnapshot()
    /// 並べ替えた一覧。
    private(set) var meetings: [SavedMeeting] = []
    var order: MeetingOrder = .newest {
        didSet { if order != oldValue { meetings = order.sorted(snapshot.meetings) } }
    }
    private(set) var protection: OutputProtection = .unknown
    var showsSidebar = false {
        willSet { if newValue, !showsSidebar, isOpen { willShowSidebar() } }
        didSet { if showsSidebar, !oldValue, isOpen { Task { await refresh() } } }
    }

    // MARK: 選んだ会議

    private var shown: Shown?
    private(set) var document: Document = .none
    private(set) var message: Message?
    private(set) var isTrashing = false
    /// 本文と一覧の、どちらでキーボードの操作を始めるか。増えたら移す。
    private(set) var textFocusRequest = 0
    private(set) var listFocusRequest = 0
    let playback: PlaybackModel

    // MARK: アプリとのつなぎ

    @ObservationIgnored var currentProtection: @MainActor () async -> OutputProtection = { .unknown }
    @ObservationIgnored var confirm: @MainActor (TrashPlan) async -> Bool = { _ in false }
    /// 確認の対象が無効になったので、画面を閉じる。
    @ObservationIgnored var dismissConfirmation: () -> Void = {}
    @ObservationIgnored var documentRemoved: (URL) -> Void = { _ in }
    @ObservationIgnored var openSettings: () -> Void = {}
    /// サイドバーを出すので、狭ければウインドウを広げる。
    @ObservationIgnored var willShowSidebar: () -> Void = {}

    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private(set) var root: URL?
    @ObservationIgnored private var isOpen = false
    /// 一覧の読み込みの番号。後から始めたものだけを使う。
    @ObservationIgnored private var scanID = 0
    /// 会議の番号。別の会議・別の保存先・閉じる操作で進め、前の会議の読み込みや確認を捨てる。
    @ObservationIgnored private var showID = 0
    @ObservationIgnored private var scanning: Task<LibrarySnapshot, any Error>?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var waitingRefresh: Task<Void, Never>?

    init(environment: Environment = Environment(), playback: PlaybackModel = PlaybackModel()) {
        self.environment = environment
        self.playback = playback
    }

    var meeting: SavedMeeting? { shown?.meeting }
    var hasSelection: Bool { shown != nil }
    var title: String {
        shown?.meeting?.title ?? shown?.location.flatMap { OutputName($0.name)?.title }
            ?? shown?.url?.deletingPathExtension().lastPathComponent ?? "議事録と録音"
    }

    /// 一覧で選んでいる行。空いた所を押しても、選択は外さない。
    var selection: SavedMeeting.ID? {
        get { shown?.isCurrent == true ? shown?.meeting?.id : nil }
        set {
            guard let newValue, newValue != selection, !isTrashing,
                let meeting = meetings.first(where: { $0.id == newValue })
            else { return }
            show(meeting)
        }
    }

    // MARK: - 開く・閉じる

    /// 完成した議事録を開く。本文を先に出し、録音の有無はその会議だけを調べる。一覧は読まない。
    func open(_ preview: MinutesPreview, at url: URL) {
        isOpen = true
        let same = shown?.url == url && shown?.meeting != nil
        let previous = same ? shown?.meeting : nil
        invalidate()
        if !same { playback.unload() }
        let location = MeetingLibrary.location(of: url)
        shown = Shown(url: url, location: location, meeting: previous, isCurrent: isCurrent(location?.root))
        document = .text(preview.document(keepsPosition: same))
        textFocusRequest += 1
        guard let location else { return }
        let id = showID
        // 投げたままにする Task: このモデルが持ち、別の会議を開くか閉じたら取り消す。
        reading = Task { [weak self, environment] in
            let found = await environment.lookup(location.root, location.name)
            guard let self, !Task.isCancelled, id == self.showID, let found else { return }
            self.shown?.meeting = found
            if previous == nil { self.playback.load(found) } else { self.playback.update(found) }
        }
        if showsSidebar { refreshSoon() }
    }

    /// メニューから履歴を開く。表示中の会議があれば、そのまま選んでおく。
    func openList() {
        let opened = isOpen && showsSidebar
        isOpen = true
        listFocusRequest += 1
        if opened { refreshSoon() } else { showsSidebar = true }
    }

    func close() {
        isOpen = false
        invalidate()
        waitingRefresh?.cancel()
        waitingRefresh = nil
        cancelScan()
        playback.close()
        shown = nil
        document = .none
        message = nil
        clearList()
        order = .newest
        showsSidebar = false
    }

    /// 保存先を変えたとき。前の場所のファイルと確認を手放す。
    func setRoot(_ url: URL?) {
        guard url != root else { return }
        root = url
        guard isOpen else { return }
        invalidate()
        cancelScan()
        clearList()
        playback.unload()
        message = nil
        if showsSidebar {
            shown = nil
            document = .none
            Task { await refresh() }
        } else if var kept = shown {
            // 本文だけを開いていたら、そのまま読める。整理はできなくなる。
            kept.isCurrent = isCurrent(kept.location?.root)
            shown = kept
            if let meeting = kept.meeting { playback.load(meeting) }
        }
    }

    private func clearList() {
        listing = .idle
        snapshot = LibrarySnapshot()
        meetings = []
    }

    private func cancelScan() {
        scanID += 1
        scanning?.cancel()
        scanning = nil
    }

    /// 前の会議のための読み込みと確認を、すべて無効にする。
    private func invalidate() {
        showID += 1
        reading?.cancel()
        reading = nil
        message = nil
        dismissConfirmation()
    }

    private func isCurrent(_ other: URL?) -> Bool {
        guard let root, let other else { return false }
        return root.resolvingSymlinksInPath().path == other.resolvingSymlinksInPath().path
    }

    // MARK: - 会議を出す

    private func show(_ meeting: SavedMeeting) {
        guard let root else { return }
        invalidate()
        playback.load(meeting)
        shown = Shown(
            url: meeting.document?.url, location: (root, meeting.name.text), meeting: meeting, isCurrent: true)
        read(meeting, keepsPosition: false)
    }

    private func read(_ meeting: SavedMeeting, keepsPosition: Bool) {
        reading?.cancel()
        guard let file = meeting.document else {
            document = .audioOnly
            return
        }
        if !keepsPosition { document = .loading }
        let id = showID
        // 投げたままにする Task: このモデルが持ち、別の会議を選ぶか閉じたら取り消す。
        reading = Task { [weak self, environment] in
            let preview = await environment.read(file.url, file.kind)
            guard let self, !Task.isCancelled, id == self.showID else { return }
            self.document =
                preview.map { .text($0.document(keepsPosition: keepsPosition)) } ?? .failed(DocumentProblem(file.url))
        }
    }

    func reread() {
        if let meeting { read(meeting, keepsPosition: false) }
    }

    // MARK: - 読み直す

    /// ウインドウに戻ったときと、会議の処理が終わったとき。続けて届く知らせは 1 回にまとめる。
    func refreshSoon() {
        guard isOpen else { return }
        waitingRefresh?.cancel()
        waitingRefresh = Task { [weak self, delay = environment.refreshDelay] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.refresh()
        }
    }

    /// 一覧を出していなければ、開いている会議だけを調べる。
    func refresh() async {
        guard isOpen else { return }
        guard showsSidebar else {
            await refreshShown()
            return
        }
        await scan()
    }

    private func refreshShown() async {
        guard !isTrashing, let shown, let location = shown.location, let old = shown.meeting else { return }
        let id = showID
        let found = await environment.lookup(location.root, location.name)
        await updateProtection()
        guard id == showID, self.shown?.meeting == old else { return }
        if let found {
            adopt(found, replacing: old)
        } else {
            playback.unload()
            message = Message(text: "この会議のファイルは、移動または削除されています。", isProblem: true)
        }
    }

    /// 処理の様子だけが変わったとき。ファイルは調べない。
    func updateProtection() async {
        guard isOpen else { return }
        let new = await currentProtection()
        if new != protection { protection = new }
    }

    private func scan() async {
        cancelScan()
        guard let root else {
            clearList()
            listing = .notChosen
            return
        }
        let id = scanID
        if listing != .ready { listing = .loading }
        let task = Task { [environment] in try await environment.scan(root) }
        scanning = task
        let result = await task.result
        await updateProtection()
        guard id == scanID, isOpen else { return }
        scanning = nil
        switch result {
        case .success(let found):
            if found != snapshot || listing != .ready {
                snapshot = found
                meetings = order.sorted(found.meetings)
            }
            listing = .ready
            reconcile()
        case .failure(let error):
            // 前の一覧を残すと、外したディスクの会議が今もあるように見える。
            clearList()
            listing = .failed(error as? LibraryProblem ?? .unreadable)
            if shown?.isCurrent == true { playback.unload() }
        }
    }

    /// 選んでいる会議を、読み直した一覧に合わせる。
    private func reconcile() {
        guard let shown else {
            showLatest()
            return
        }
        guard shown.isCurrent, !isTrashing, let old = shown.meeting else { return }
        if let same = snapshot.meetings.first(where: { $0.id == old.id }) ?? renamed(old) {
            adopt(same, replacing: old)
        } else {
            // 移した結果の知らせは、別の会議へ進んでも、何も無くなっても残す。
            let message = message
            if let next = neighbor(of: old) {
                show(next)
            } else {
                invalidate()
                playback.unload()
                self.shown = nil
                document = .none
            }
            self.message = message
        }
    }

    /// 初回は、読める文書のある最新の会議。
    private func showLatest() {
        let newest = MeetingOrder.newest.sorted(snapshot.meetings)
        if let latest = newest.first(where: { $0.document != nil }) ?? newest.first { show(latest) }
    }

    /// 議事録ができると、仮の会議名のファイルに名前が付く。日時と ID が同じ 1 件だけなら、同じ会議とみなす。
    /// 選択を引き継ぐためだけに使い、ゴミ箱へ移す対象を決めるのには使わない。
    private func renamed(_ old: SavedMeeting) -> SavedMeeting? {
        let matches = snapshot.meetings.filter {
            $0.name.shortID == old.name.shortID && $0.name.start == old.name.start
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// 消えた会議のあった所の、次か前の行。
    private func neighbor(of old: SavedMeeting) -> SavedMeeting? {
        let rows = order.sorted(snapshot.meetings + [old])
        guard let index = rows.firstIndex(where: { $0.id == old.id }) else { return nil }
        return index + 1 < rows.count ? rows[index + 1] : index > 0 ? rows[index - 1] : nil
    }

    /// 同じ会議の新しい様子。変わった所だけを差し替える。
    private func adopt(_ new: SavedMeeting, replacing old: SavedMeeting) {
        shown?.meeting = new
        shown?.url = new.document?.url
        shown?.location?.name = new.name.text
        playback.update(new)
        let (before, after) = (old.document, new.document)
        if case .failed = document {
            read(new, keepsPosition: false)
        } else if before?.kind != after?.kind || before?.identity != after?.identity {
            read(new, keepsPosition: before?.kind == after?.kind)
        }
    }

    func dismissMessage() { message = nil }

    // MARK: - 録音

    func selectTrack(_ track: RecordingTrack) {
        if let meeting { playback.select(track, in: meeting) }
    }

    // MARK: - ゴミ箱

    /// メニューの項目を押せない理由。押せるなら nil。
    func refusal(for kind: TrashKind) -> TrashRefusal? {
        guard let shown, let meeting = shown.meeting, kind.files.contains(where: { meeting.files[$0] != nil }) else {
            return .nothing
        }
        guard shown.isCurrent else { return .folderUnavailable }
        // 一覧を読む前は、まだ分からない。押したときに確かめる。
        return listing == .ready ? protection.refusal(for: meeting) : nil
    }

    var isFromPreviousFolder: Bool { shown?.location != nil && shown?.isCurrent == false }

    func trash(_ kind: TrashKind) async {
        guard !isTrashing, let root, let shown, shown.isCurrent, let meeting = shown.meeting else { return }
        isTrashing = true
        defer { isTrashing = false }
        message = nil
        // 確認の画面を出す前に止める。取り消したら、同じ位置で待つ。
        playback.pause()
        let id = showID
        func isValid() -> Bool { id == showID && root == self.root }

        if let refusal = await currentProtection().refusal(for: meeting) {
            if isValid() { message = refusal.message(kind) }
            return
        }
        let plan: TrashPlan
        switch await environment.plan(root, kind, meeting.name.text) {
        case .success(let made): plan = made
        case .failure(let refusal):
            if isValid() { message = refusal.message(kind) }
            return
        }
        guard isValid(), await confirm(plan), isValid() else { return }
        // 確認を待つ間に、処理の様子が変わったかもしれない。
        if let refusal = await currentProtection().refusal(for: meeting) {
            if isValid() { message = refusal.message(kind) }
            return
        }
        guard isValid() else { return }
        playback.release()
        let outcome =
            await environment.execute(root, plan)
            ?? TrashOutcome(kind: kind, requested: plan.files.map(\.kind), failure: .failed)
        for file in plan.files where file.kind.isDocument && outcome.moved.contains(file.kind) {
            documentRemoved(file.url)
        }
        guard isValid() else {
            // 待つ間に別の会議を開いていた。表示中の会議が同じでも、手放したファイルを読み直す。
            refreshSoon()
            return
        }
        message = outcome.message(for: plan.meeting)
        await finishTrashing(meeting, root: root, id: id)
    }

    /// 結果は思い込みで決めず、残っているファイルから作り直す。
    private func finishTrashing(_ old: SavedMeeting, root: URL, id: Int) async {
        let found = await environment.lookup(root, old.name.text)
        guard id == showID else { return }
        isTrashing = false
        if let found { adopt(found, replacing: old) }
        // 最後の 1 つを移したときは、隣の会議を探すために一覧が要る。
        if showsSidebar || found == nil { await scan() }
    }

    // MARK: - ほかのアプリ

    func openExternally() {
        guard let url = meeting?.document?.url ?? shown?.url else { return }
        if !NSWorkspace.shared.open(url) { revealInFinder() }
    }

    /// - Parameter kinds: 見せるもの。省くと、読んでいる文書（無ければ録音）。
    func revealInFinder(_ kinds: [MeetingFileKind] = []) {
        let document = [meeting?.document?.url ?? shown?.url].compactMap(\.self)
        let recordings = meeting?.recordings.map(\.url) ?? []
        let chosen = kinds.compactMap { meeting?.files[$0]?.url }
        let existing = [chosen, document, recordings]
            .map { $0.filter { FileManager.default.fileExists(atPath: $0.path) } }.first { !$0.isEmpty }
        if let existing { NSWorkspace.shared.activateFileViewerSelecting(existing) } else { revealFolder() }
    }

    func revealFolder() {
        if let root { NSWorkspace.shared.open(root) }
    }
}
