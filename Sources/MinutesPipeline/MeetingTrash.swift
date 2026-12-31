import Foundation
import MinutesCore

/// 履歴からゴミ箱へ移すもの。1 つの会議の、録音だけか、残っているもの全部。
package enum TrashKind: Sendable, Equatable {
    case recordings, meeting

    /// 移す順。途中で止まっても会議が一覧に残り、もう一度移せるよう、読む文書を最後にする。
    package var files: [MeetingFileKind] {
        switch self {
        case .recordings: MeetingFileKind.recordings
        case .meeting: MeetingFileKind.recordings + [.metadata, .transcript, .minutes]
        }
    }
}

package enum TrashRefusal: Error, Sendable, Equatable {
    /// 移すものが無い。
    case nothing
    /// 録音・処理・名前の確認を待っている会議。
    case processing
    /// 処理の一覧を読めず、処理中かを確かめられない。
    case unknownState
    /// 確認したあとに、保存先かファイルが変わった。
    case changed
    /// リンク、エイリアス、フォルダなど、ふつうのファイルではない。
    case notRegular
    /// このアプリが保存したものだと確かめられない。
    case unverifiedOrigin
    /// ほかの処理が保存先に書いている。
    case busy
    case folderUnavailable
    case noPermission
    /// ゴミ箱の無いディスク。
    case unsupported
    case failed
}

/// 確認の画面を出した時点の対象。確かめ直すときに、これと 1 つでも違えば移さない。
package struct TrashPlan: Sendable, Equatable {
    package let kind: TrashKind
    package let meeting: SavedMeeting
    package let files: [MeetingFile]
    /// 移したあとに残る種類。
    package let remaining: [MeetingFileKind]
    /// 同期している場所。ほかの機器からも消えうる。
    package let isSynced: Bool
    let folder: FileIdentity
    /// ファイルのあるフォルダ（`議事録/` と `録音/`）。
    let directories: [URL: FileIdentity]

    package var total: ByteTotal { files.reduce(into: ByteTotal()) { $0.add($1) } }
}

package struct TrashOutcome: Sendable, Equatable {
    package let kind: TrashKind
    package let requested: [MeetingFileKind]
    package var moved: [MeetingFileKind]
    /// 途中で止まった理由。全部を移せたら nil。
    package var failure: TrashRefusal?

    package init(
        kind: TrashKind, requested: [MeetingFileKind], moved: [MeetingFileKind] = [], failure: TrashRefusal? = nil
    ) {
        self.kind = kind
        self.requested = requested
        self.moved = moved
        self.failure = failure
    }
}

/// 会議のファイルを、1 つずつ確かめながらゴミ箱へ移す。完全には消さない。
/// 名前の前方一致では選ばず、`MeetingLibrary` が組み立てた場所だけを扱う。
package struct MeetingTrash: Sendable {
    private let library: MeetingLibrary
    private let trash: @Sendable (URL) throws -> Void

    package init(
        library: MeetingLibrary,
        trash: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    ) {
        self.library = library
        self.trash = trash
    }

    /// 確認の画面を出す前に、今のファイルから対象を決める。
    package func plan(_ kind: TrashKind, name: String) throws(TrashRefusal) -> TrashPlan {
        let folder: FileIdentity
        do { folder = try library.folderIdentity() } catch { throw .folderUnavailable }
        guard let meeting = library.meeting(named: name) else { throw .nothing }
        let files = kind.files.compactMap { meeting.files[$0] }
        guard let first = files.first else {
            // 一覧には出さないリンクなどが、その名前で置いてある。
            let exists = kind.files.contains {
                library.locations(of: $0, name: name).contains { (try? FileIdentity($0)) != nil }
            }
            throw exists ? .notRegular : .nothing
        }
        var directories: [URL: FileIdentity] = [:]
        for file in files {
            let directory = file.url.deletingLastPathComponent()
            if directories[directory] == nil { directories[directory] = try Self.realDirectory(directory) }
            try Self.check(file)
        }
        guard Self.isVerified(meeting, kind: kind) else { throw .unverifiedOrigin }
        return TrashPlan(
            kind: kind, meeting: meeting, files: files,
            remaining: MeetingFileKind.allCases.filter { meeting.files[$0] != nil && !kind.files.contains($0) },
            isSynced: Self.isSynced(first.url), folder: folder, directories: directories)
    }

    /// 1 つでも変わっていれば何も移さない。途中で失敗したら、そこで止める。
    package func execute(_ plan: TrashPlan) -> TrashOutcome {
        var outcome = TrashOutcome(kind: plan.kind, requested: plan.files.map(\.kind))
        do throws(TrashRefusal) {
            // 確認の画面に出さなかったファイルが、あとから増えていないか。
            guard let current = library.meeting(named: plan.meeting.id.name),
                plan.kind.files.compactMap({ current.files[$0]?.kind }) == outcome.requested
            else { throw .changed }
            for file in plan.files { try verify(file, plan) }
            for file in plan.files {
                try move(file, plan)
                outcome.moved.append(file.kind)
            }
        } catch { outcome.failure = error }
        return outcome
    }

    private func move(_ file: MeetingFile, _ plan: TrashPlan) throws(TrashRefusal) {
        var coordination: NSError?
        var result: Result<Void, TrashRefusal> = .failure(.failed)
        // ほかのアプリの編集と重ねない。待っている間に変わりうるので、中でもう一度確かめる。
        NSFileCoordinator().coordinate(writingItemAt: file.url, options: .forDeleting, error: &coordination) { target in
            do throws(TrashRefusal) {
                guard target == file.url else { throw .changed }
                let lease = try lease()
                defer { withExtendedLifetime(lease) {} }
                try verify(file, plan)
                do { try trash(target) } catch { throw Self.refusal(error) }
                result = .success(())
            } catch { result = .failure(error) }
        }
        if coordination != nil { throw .busy }
        try result.get()
    }

    /// 書き込みの側（`OutputFolder`）と同じロック。持つのは、確かめて移す一瞬だけ。
    private func lease() throws(TrashRefusal) -> FileLease {
        let lease: FileLease?
        do { lease = try OutputFolder(root: library.root).lease() } catch { throw .folderUnavailable }
        guard let lease else { throw .busy }
        return lease
    }

    private func verify(_ file: MeetingFile, _ plan: TrashPlan) throws(TrashRefusal) {
        guard let folder = try? library.folderIdentity() else { throw .folderUnavailable }
        let parent = file.url.deletingLastPathComponent()
        guard folder.isSameFile(as: plan.folder), let directory = plan.directories[parent],
            try Self.realDirectory(parent).isSameFile(as: directory),
            (try? FileIdentity(file.url)) == file.identity
        else { throw .changed }
        try Self.check(file)
    }

    /// 保存先の中の `議事録/`・`録音/` がリンクなら、別の場所のファイルを動かしてしまう。
    private static func realDirectory(_ url: URL) throws(TrashRefusal) -> FileIdentity {
        guard let identity = try? FileIdentity(url) else { throw .folderUnavailable }
        guard identity.isDirectory else { throw .notRegular }
        return identity
    }

    private static func check(_ file: MeetingFile) throws(TrashRefusal) {
        guard let identity = file.identity else { throw .noPermission }
        // 2 か所から参照されるファイル（ハードリンク）は、ほかの場所の原音かもしれない。
        guard identity.isRegular, identity.links == 1,
            (try? file.url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == false
        else { throw .notRegular }
    }

    /// 名前の形が合うだけでは、このアプリの出力とは限らない。同じ名前のファイルがほかにもあるか、中身で確かめる。
    private static func isVerified(_ meeting: SavedMeeting, kind: TrashKind) -> Bool {
        if meeting.files.count > 1 { return true }
        guard kind == .meeting, let file = meeting.document, let identity = file.identity,
            !identity.isPlaceholder, identity.size <= 64 * 1024 * 1024,
            let data = try? Data(contentsOf: file.url, options: .mappedIfSafe)
        else { return false }
        if file.kind == .minutes {
            return [OutputFolder.transcriptSeparator, OutputFolder.formerTranscriptSeparator].contains {
                data.range(of: Data($0.utf8)) != nil
            }
        }
        return !TranscriptTimestamp.all(in: String(decoding: data, as: UTF8.self)).isEmpty
    }

    /// iCloud Drive か、クラウドストレージのアプリの場所。
    private static func isSynced(_ url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true { return true }
        let path = url.resolvingSymlinksInPath().path
        return path.contains("/Library/CloudStorage/") || path.contains("/Library/Mobile Documents/")
    }

    private static func refusal(_ error: any Error) -> TrashRefusal {
        switch error {
        case CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile: .changed
        case CocoaError.fileWriteNoPermission, CocoaError.fileWriteVolumeReadOnly, CocoaError.fileReadNoPermission:
            .noPermission
        case CocoaError.featureUnsupported: .unsupported
        default: .failed
        }
    }
}

/// 録音・処理が終わっていない会議。仕上げの途中でファイルの名前が変わるので、変わらない ID で見分ける。
package enum OutputProtection: Sendable, Equatable {
    /// 処理の一覧を読めていない。どの会議も動かさない。
    case unknown
    case pending(Set<String>)

    package func refusal(for meeting: SavedMeeting) -> TrashRefusal? {
        switch self {
        case .unknown: .unknownState
        case .pending(let ids): ids.contains(meeting.name.shortID) ? .processing : nil
        }
    }

    package func isProcessing(_ meeting: SavedMeeting) -> Bool { refusal(for: meeting) == .processing }

    package func adding(_ ids: some Sequence<UUID>) -> OutputProtection {
        guard case .pending(let current) = self else { return self }
        return .pending(current.union(ids.map(OutputNaming.shortID)))
    }

    fileprivate init(_ entries: [JobQueue.Entry]) {
        self = .pending(Set(entries.filter { !$0.state.isTerminal }.map { OutputNaming.shortID($0.spec.id) }))
    }
}

extension JobQueue {
    /// 復旧が済むまでと、一覧を保存できなくなったあとは `unknown`（次の起動で、続きから処理し直すため）。
    package var protection: OutputProtection { isTracking ? OutputProtection(snapshot) : .unknown }

    /// 順番待ちを動かしていないとき（モデルや保存先が無いなど）に、保存された一覧から調べる。書き換えない。
    package static func savedProtection(at fileURL: URL) -> OutputProtection {
        (try? JobQueueStore(fileURL: fileURL).load()).map { OutputProtection($0.jobs) } ?? .unknown
    }
}
