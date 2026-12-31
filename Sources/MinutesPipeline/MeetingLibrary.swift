import Darwin
import Foundation
import MinutesCore

/// 会議ごとに保存するファイルの種類。
package enum MeetingFileKind: Sendable, Hashable, CaseIterable {
    case minutes, transcript, appAudio, micAudio, mixAudio, metadata

    package static let recordings: [MeetingFileKind] = [.appAudio, .micAudio, .mixAudio]

    /// 共通の名前の後ろに付くもの（`OutputFolder`・`RecordingFiles` と同じ）。前の版のものも、後ろに並べる。
    var suffixes: [String] {
        switch self {
        case .minutes: [".md"]
        case .transcript: [".txt"]
        case .appAudio: RecordingFiles.Suffixes.all.map(\.app)
        case .micAudio: RecordingFiles.Suffixes.all.map(\.mic)
        case .mixAudio: RecordingFiles.Suffixes.all.map(\.mix)
        case .metadata: RecordingFiles.Suffixes.all.map(\.meta)
        }
    }

    package var isDocument: Bool { self == .minutes || self == .transcript }
    package var isRecording: Bool { Self.recordings.contains(self) }

    package init(_ track: RecordingTrack) {
        self =
            switch track {
            case .mix: .mixAudio
            case .app: .appAudio
            case .mic: .micAudio
            }
    }
}

/// 同じファイルかを見分ける値。中身は読まない。
package struct FileIdentity: Sendable, Equatable {
    package let device: Int32
    package let inode: UInt64
    package let size: Int64
    private let seconds: Int
    private let nanoseconds: Int
    let links: UInt16
    let isRegular: Bool
    let isDirectory: Bool
    /// クラウドにあり、この Mac に中身が無い。読むとダウンロードが始まる。
    package let isPlaceholder: Bool

    /// - Parameter following: リンクの先を見るか。利用者が選んだ保存先はリンクでもよいが、その中のファイルでは見ない。
    /// - Throws: `POSIXError`
    init(_ url: URL, following: Bool = false) throws {
        var info = stat()
        guard (following ? stat(url.path, &info) : lstat(url.path, &info)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        device = info.st_dev
        inode = info.st_ino
        size = Int64(info.st_size)
        (seconds, nanoseconds) = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        links = info.st_nlink
        isRegular = info.st_mode & S_IFMT == S_IFREG
        isDirectory = info.st_mode & S_IFMT == S_IFDIR
        isPlaceholder = info.st_flags & UInt32(SF_DATALESS) != 0
    }

    /// 移しても変わらない部分だけを比べる。
    package func isSameFile(as other: FileIdentity) -> Bool { device == other.device && inode == other.inode }
}

package struct MeetingFile: Sendable, Equatable {
    package let kind: MeetingFileKind
    package let url: URL
    /// 調べられなければ nil。
    package let identity: FileIdentity?
    package var size: Int64? { identity?.size }
}

/// 論理サイズの合計。調べられないものは数だけを持つ。
package struct ByteTotal: Sendable, Equatable {
    package var bytes: Int64 = 0
    package var files = 0
    package var unknown = 0

    package init() {}

    package mutating func add(_ file: MeetingFile) {
        files += 1
        if let size = file.size { bytes += size } else { unknown += 1 }
    }

    package static func + (left: ByteTotal, right: ByteTotal) -> ByteTotal {
        var sum = left
        sum.bytes += right.bytes
        sum.files += right.files
        sum.unknown += right.unknown
        return sum
    }
}

/// 保存先に残っている 1 回の会議。
package struct SavedMeeting: Sendable, Equatable, Identifiable {
    /// 保存先と、共通のファイル名の全体。
    package struct ID: Sendable, Hashable {
        let device: Int32
        let inode: UInt64
        package let name: String
    }

    package let id: ID
    package let name: OutputName
    package let title: String
    package let start: Date
    /// マイク − アプリ音声（秒）。説明のファイルを読めなければ nil。
    package let micDelaySeconds: Double?
    package let files: [MeetingFileKind: MeetingFile]

    package var recordings: [MeetingFile] { MeetingFileKind.recordings.compactMap { files[$0] } }
    package var recordingTotal: ByteTotal {
        recordings.reduce(into: ByteTotal()) { $0.add($1) }
    }
    /// 読む文書。議事録が無ければ、残っている文字起こし。
    package var document: MeetingFile? { files[.minutes] ?? files[.transcript] }
}

package enum MeetingOrder: String, Sendable, CaseIterable {
    case newest, largestRecording

    package func sorted(_ meetings: [SavedMeeting]) -> [SavedMeeting] {
        func newer(_ a: SavedMeeting, _ b: SavedMeeting) -> Bool {
            a.start != b.start ? a.start > b.start : a.name.text < b.name.text
        }
        switch self {
        case .newest: return meetings.sorted(by: newer)
        case .largestRecording:
            // 大きさの分からない録音がある会議は、比べられないので末尾にまとめる。
            return meetings.map { ($0, $0.recordingTotal) }.sorted { a, b in
                if (a.1.unknown > 0) != (b.1.unknown > 0) { return a.1.unknown == 0 }
                if a.1.unknown == 0, a.1.bytes != b.1.bytes { return a.1.bytes > b.1.bytes }
                return newer(a.0, b.0)
            }.map(\.0)
        }
    }
}

/// 保存先を調べた結果。
package struct LibrarySnapshot: Sendable, Equatable {
    /// 並べ替える前。
    package var meetings: [SavedMeeting] = []
    package var recordings = ByteTotal()
    package var minutes = ByteTotal()
    package var transcripts = ByteTotal()
    /// 説明のファイル。これだけが残った会議は一覧に出さないが、大きさには数える。
    package var metadata = ByteTotal()
    /// 名前の形が違うので、会議にまとめなかったファイルの数。
    package var unrecognized = 0

    package init() {}

    package var total: ByteTotal { recordings + minutes + transcripts + metadata }
}

package enum LibraryProblem: Error, Sendable, Equatable {
    /// 保存先が無い。ディスクを外したか、フォルダを移した。
    case missing
    case noPermission
    case unreadable
}

/// 保存先の `議事録/` と `録音/` の直下から、会議の一覧を作る。前の版のフォルダ（`protocols/`・`recordings/`）も見る。
/// 名前と大きさと説明のファイル（`_録音情報.json`）だけを見て、議事録の本文と音声は読まない。
package struct MeetingLibrary: Sendable {
    package let root: URL
    private let timeZone: TimeZone

    package init(root: URL, timeZone: TimeZone = .autoupdatingCurrent) {
        self.root = root
        self.timeZone = timeZone
    }

    /// 全部の会議を調べる。途中で要らなくなったら `CancellationError`。
    package func scan(isCancelled: () -> Bool = { false }) throws -> LibrarySnapshot {
        let folder = try folderIdentity()
        // 権限が無いと、中のフォルダは「無い」と返る。空の履歴と間違えないよう、先に確かめる。
        guard access(root.path, R_OK | X_OK) == 0 else { throw LibraryProblem.noPermission }
        var snapshot = LibrarySnapshot()
        var groups: [String: [MeetingFileKind: MeetingFile]] = [:]
        for documents in [true, false] {
            for directory in directories(documents: documents) {
                for (index, file) in try names(in: directory).enumerated() where !file.hasPrefix(".") {
                    if index % 256 == 0, isCancelled() { throw CancellationError() }
                    guard let (kind, name) = Self.kind(of: file, documents: documents) else { continue }
                    guard OutputName(name, timeZone: timeZone) != nil else {
                        snapshot.unrecognized += 1
                        continue
                    }
                    // 同じ会議の同じ種類が前の版のフォルダにもあれば、先に見た今のフォルダの方を使う。
                    guard groups[name]?[kind] == nil,
                        let found = Self.file(kind, at: directory.appendingPathComponent(file))
                    else { continue }
                    groups[name, default: [:]][kind] = found
                }
            }
        }
        for (name, files) in groups {
            if isCancelled() { throw CancellationError() }
            for file in files.values { snapshot.add(file) }
            if let meeting = meeting(name, files: files, folder: folder) { snapshot.meetings.append(meeting) }
        }
        return snapshot
    }

    /// 1 つの会議だけを、決まった名前のファイルから調べる。フォルダの一覧は読まない。
    package func meeting(named name: String) -> SavedMeeting? {
        guard let folder = try? folderIdentity() else { return nil }
        var files: [MeetingFileKind: MeetingFile] = [:]
        for kind in MeetingFileKind.allCases {
            files[kind] = locations(of: kind, name: name).lazy.compactMap { Self.file(kind, at: $0) }.first
        }
        return meeting(name, files: files, folder: folder)
    }

    /// 議事録か文字起こしのファイルから、保存先と会議の名前を求める。今の形でなければ nil。
    package static func location(of document: URL) -> (root: URL, name: String)? {
        let directory = document.deletingLastPathComponent()
        let root = directory.deletingLastPathComponent()
        guard
            OutputFolder(root: root).minutesDirectories.contains(where: {
                $0.lastPathComponent == directory.lastPathComponent
            }),
            let (_, name) = kind(of: document.lastPathComponent, documents: true), OutputName(name) != nil
        else { return nil }
        return (root, name)
    }

    private func directories(documents: Bool) -> [URL] {
        let output = OutputFolder(root: root)
        return documents ? output.minutesDirectories : output.recordingsDirectories
    }

    /// 会議のファイルがありうる場所。先頭が今の場所で、後ろは前の版のもの。
    func locations(of kind: MeetingFileKind, name: String) -> [URL] {
        directories(documents: kind.isDocument).flatMap { directory in
            kind.suffixes.map { directory.appendingPathComponent(name + $0) }
        }
    }

    /// 保存先そのもの。利用者がリンクを選んでいることもあるので、先を見る。
    func folderIdentity() throws(LibraryProblem) -> FileIdentity {
        do {
            let identity = try FileIdentity(root, following: true)
            guard identity.isDirectory else { throw LibraryProblem.missing }
            return identity
        } catch { throw Self.problem(error) }
    }

    /// まだ何も保存していなければ、フォルダが無いので空。
    private func names(in directory: URL) throws(LibraryProblem) -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch { throw Self.problem(error) }
    }

    private static func problem(_ error: any Error) -> LibraryProblem {
        switch error {
        case let problem as LibraryProblem: problem
        case POSIXError.ENOENT, POSIXError.ENOTDIR: .missing
        case POSIXError.EACCES, POSIXError.EPERM, CocoaError.fileReadNoPermission: .noPermission
        default: .unreadable
        }
    }

    private static func kind(of file: String, documents: Bool) -> (MeetingFileKind, name: String)? {
        for kind in MeetingFileKind.allCases where kind.isDocument == documents {
            guard let suffix = kind.suffixes.first(where: file.hasSuffix) else { continue }
            return (kind, String(file.dropLast(suffix.count)))
        }
        return nil
    }

    /// 無いものと、リンクやフォルダは nil。大きさを読めないだけなら、分からないものとして残す。
    private static func file(_ kind: MeetingFileKind, at url: URL) -> MeetingFile? {
        do {
            let identity = try FileIdentity(url)
            return identity.isRegular ? MeetingFile(kind: kind, url: url, identity: identity) : nil
        } catch POSIXError.ENOENT, POSIXError.ENOTDIR {
            return nil
        } catch {
            return MeetingFile(kind: kind, url: url, identity: nil)
        }
    }

    /// 説明のファイルしか無ければ nil。
    private func meeting(_ name: String, files: [MeetingFileKind: MeetingFile], folder: FileIdentity) -> SavedMeeting? {
        guard files.keys.contains(where: { $0 != .metadata }), let parsed = OutputName(name, timeZone: timeZone)
        else { return nil }
        let metadata = files[.metadata].flatMap(Self.metadata)
        return SavedMeeting(
            id: .init(device: folder.device, inode: folder.inode, name: name), name: parsed,
            title: metadata.flatMap { Self.title($0, name: parsed) } ?? parsed.title,
            start: metadata.flatMap { Self.start($0, name: parsed) } ?? parsed.start,
            micDelaySeconds: metadata?.micDelaySeconds, files: files)
    }

    /// 名前の付いた説明は数百バイト。大きすぎるものと、ダウンロードが要るものは読まない。
    private static func metadata(_ file: MeetingFile) -> RecordingMetadata? {
        guard let identity = file.identity, !identity.isPlaceholder, identity.size <= 64 * 1024 else { return nil }
        return RecordingMetadata(contentsOf: file.url)
    }

    /// ファイル名は小文字になり記号も落ちるので、同じ会議名だと確かめられたときだけ、元の書き方で見せる。
    private static func title(_ metadata: RecordingMetadata, name: OutputName) -> String? {
        let title = metadata.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 200, title.rangeOfCharacter(from: .controlCharacters) == nil,
            // 拾い直した録音では、会議名の所に録音のファイル名が入っている。
            OutputName(title) == nil
        else { return nil }
        let slugs = [title, String(title.prefix(Tuning.fileTitleLength))].map(OutputNaming.slug)
        return slugs.contains(name.title) ? title : nil
    }

    /// 名前の日時は分までで、録った場所の時刻。時差で説明できる範囲（1 日強）だけ、説明の方を使う。
    private static func start(_ metadata: RecordingMetadata, name: OutputName) -> Date? {
        abs(metadata.startedAt.timeIntervalSince(name.start)) <= 27 * 60 * 60 ? metadata.startedAt : nil
    }
}

extension LibrarySnapshot {
    fileprivate mutating func add(_ file: MeetingFile) {
        switch file.kind {
        case .minutes: minutes.add(file)
        case .transcript: transcripts.add(file)
        case .appAudio, .micAudio, .mixAudio: recordings.add(file)
        case .metadata: metadata.add(file)
        }
    }
}
