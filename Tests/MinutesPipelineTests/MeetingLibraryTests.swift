import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

/// 架空の会議を、アプリが保存する形で一時フォルダに置く。
struct LibraryFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("minutes-library-\(UUID().uuidString)")
    static let start = Date(timeIntervalSince1970: 1_798_419_600)

    var output: OutputFolder { OutputFolder(root: root) }
    var library: MeetingLibrary { MeetingLibrary(root: root) }

    init() throws {
        for folder in [output.minutesDirectory, output.recordingsDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    /// - Returns: 共通の名前。
    @discardableResult
    func add(
        _ title: String, at start: Date = Self.start, id: UUID = UUID(),
        kinds: [MeetingFileKind] = MeetingFileKind.allCases, size: Int = 100, delay: Double = 0,
        metadataTitle: String? = nil, metadataStart: Date? = nil
    ) throws -> String {
        let name = OutputNaming.basename(title: title, start: start, id: id)
        for kind in kinds {
            let url = library.locations(of: kind, name: name)[0]
            switch kind {
            case .minutes:
                try Data(("# \(title)" + OutputFolder.transcriptSeparator + "[00:00] A: はい").utf8).write(to: url)
            case .transcript: try Data("[00:00] A: はい".utf8).write(to: url)
            case .appAudio, .micAudio, .mixAudio: try Data(count: size).write(to: url)
            case .metadata:
                try RecordingMetadata(
                    title: metadataTitle ?? title, appName: "架空", startedAt: metadataStart ?? start,
                    stoppedAt: start.addingTimeInterval(60), micDelaySeconds: delay,
                    files: RecordingFiles(directory: output.recordingsDirectory, name: name)
                ).write(to: url)
            }
        }
        return name
    }

    func url(_ kind: MeetingFileKind, _ name: String) -> URL { library.locations(of: kind, name: name)[0] }
    func exists(_ kind: MeetingFileKind, _ name: String) -> Bool {
        FileManager.default.fileExists(atPath: url(kind, name).path)
    }
}

@Suite struct MeetingLibraryTests {
    @Test func groupsFilesByTheWholeName() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let (a, b) = (UUID(), UUID())
        // 同じ会議名・同じ時刻でも、ID が違えば別の会議。
        let first = try box.add("定例_会", id: a)
        let second = try box.add("定例_会", id: b, kinds: [.minutes])
        // 同じ ID でも、名前が違えば別の会議。
        let third = try box.add("別の会", id: a, kinds: [.transcript])
        let snapshot = try box.library.scan()
        #expect(Set(snapshot.meetings.map(\.name.text)) == [first, second, third])
        let full = try #require(snapshot.meetings.first { $0.name.text == first })
        #expect(full.files.count == 6)
        #expect(full.recordings.map(\.kind) == [.appAudio, .micAudio, .mixAudio])
        #expect(full.recordingTotal.bytes == 300)
        #expect(full.document?.kind == .minutes)
        let textOnly = try #require(snapshot.meetings.first { $0.name.text == third })
        #expect(textOnly.document?.kind == .transcript)
        #expect(box.library.meeting(named: first) == full)
    }

    @Test func totalsCountEveryRecognizedFileOnce() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let only = try box.add("説明だけ", kinds: [.metadata])
        let name = try box.add("定例", size: 1_000)
        try Data("x".utf8).write(to: box.output.minutesDirectory.appendingPathComponent("メモ.md"))
        try Data("x".utf8).write(to: box.output.recordingsDirectory.appendingPathComponent("取り込み.wav"))
        try Data("x".utf8).write(to: box.output.recordingsDirectory.appendingPathComponent("改名_相手側.wav"))
        try Data("x".utf8).write(to: box.output.minutesDirectory.appendingPathComponent(".\(name).md"))
        let snapshot = try box.library.scan()
        // 説明だけになった会議は、一覧に出さずに大きさへ数える。
        #expect(snapshot.meetings.map(\.name.text) == [name])
        #expect(snapshot.recordings.bytes == 3_000)
        #expect(snapshot.metadata.files == 2)
        #expect(snapshot.unrecognized == 2)
        let files = [(MeetingFileKind.metadata, only)] + MeetingFileKind.allCases.map { ($0, name) }
        let expected = try files.reduce(Int64(0)) { sum, file in
            sum + Int64(try #require(box.url(file.0, file.1).resourceValues(forKeys: [.fileSizeKey]).fileSize))
        }
        #expect(snapshot.total.bytes == expected)
        #expect(snapshot.total.files == 7)
    }

    /// 本文と音声を開けないようにしても、一覧と大きさが出る（中身を読んでいない）。
    @Test func neverOpensMinutesOrAudio() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例")
        for kind in MeetingFileKind.allCases where kind != .metadata {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: box.url(kind, name).path)
        }
        let meeting = try #require(try box.library.scan().meetings.first)
        #expect(meeting.files.count == 6)
        #expect(meeting.recordingTotal == box.library.meeting(named: name)?.recordingTotal)
        #expect(meeting.recordingTotal.unknown == 0)
        #expect(meeting.recordingTotal.bytes == 300)
    }

    @Test func ignoresLinksAndFolders() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例", kinds: [.minutes])
        let other = box.root.appendingPathComponent("原音.wav")
        try Data(count: 50).write(to: other)
        try FileManager.default.createSymbolicLink(at: box.url(.appAudio, name), withDestinationURL: other)
        try FileManager.default.createDirectory(at: box.url(.micAudio, name), withIntermediateDirectories: false)
        let snapshot = try box.library.scan()
        #expect(snapshot.meetings.first?.files.keys.sorted { "\($0)" < "\($1)" } == [.minutes])
        #expect(snapshot.recordings.files == 0)
    }

    @Test func metadataImprovesTheTitleOnlyWhenItMatches() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let day: TimeInterval = 86_400
        let real = LibraryFixture.start.addingTimeInterval(20)
        let good = try box.add("Weekly Sync", metadataTitle: "Weekly Sync", metadataStart: real)
        let other = try box.add("定例", metadataTitle: "まったく別の会議", metadataStart: real.addingTimeInterval(10 * day))
        let broken = try box.add("壊れた説明", kinds: [.minutes])
        try Data("{".utf8).write(to: box.url(.metadata, broken))
        let meetings = Dictionary(
            uniqueKeysWithValues: try box.library.scan().meetings.map { ($0.name.text, $0) })
        #expect(meetings[good]?.title == "Weekly Sync")
        #expect(meetings[good]?.start == real)
        #expect(meetings[other]?.title == "定例")
        #expect(meetings[other]?.start == LibraryFixture.start)
        #expect(meetings[broken]?.title == "壊れた説明")
        #expect(meetings[broken]?.micDelaySeconds == nil)
    }

    @Test func distinguishesEmptyFromMissing() throws {
        let box = try LibraryFixture()
        try FileManager.default.removeItem(at: box.output.minutesDirectory)
        try FileManager.default.removeItem(at: box.output.recordingsDirectory)
        #expect(try box.library.scan() == LibrarySnapshot())
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: box.root.path)
        #expect(throws: LibraryProblem.noPermission) { try box.library.scan() }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: box.root.path)
        box.remove()
        #expect(throws: LibraryProblem.missing) { try box.library.scan() }
    }

    @Test func cancelledScanStops() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        try box.add("定例")
        #expect(throws: CancellationError.self) { try box.library.scan(isCancelled: { true }) }
    }

    @Test func sortsByDateOrRecordingSize() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        func at(_ minutes: Double) -> Date { LibraryFixture.start.addingTimeInterval(minutes * 60) }
        try box.add("古くて大きい", at: at(0), size: 900)
        try box.add("同じ大きさで新しい", at: at(3), size: 100)
        try box.add("同じ大きさで古い", at: at(2), size: 100)
        try box.add("録音なし", at: at(9), kinds: [.minutes])
        var meetings = try box.library.scan().meetings
        // 大きさを調べられない録音がある会議。
        let unknown = try #require(meetings.first { $0.title == "古くて大きい" })
        meetings.append(
            SavedMeeting(
                id: .init(device: 0, inode: 0, name: "不明"), name: unknown.name, title: "不明", start: at(5),
                micDelaySeconds: nil,
                files: [.mixAudio: MeetingFile(kind: .mixAudio, url: box.root, identity: nil)]))
        #expect(
            MeetingOrder.newest.sorted(meetings).map(\.title)
                == ["録音なし", "不明", "同じ大きさで新しい", "同じ大きさで古い", "古くて大きい"])
        #expect(
            MeetingOrder.largestRecording.sorted(meetings).map(\.title)
                == ["古くて大きい", "同じ大きさで新しい", "同じ大きさで古い", "録音なし", "不明"])
    }

    @Test func findsTheMeetingOfADocument() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例")
        for kind in [MeetingFileKind.minutes, .transcript] {
            let location = try #require(MeetingLibrary.location(of: box.url(kind, name)))
            #expect(location.name == name)
            #expect(location.root.path == box.root.path)
        }
        #expect(MeetingLibrary.location(of: box.output.minutesDirectory.appendingPathComponent("メモ.md")) == nil)
        #expect(MeetingLibrary.location(of: box.root.appendingPathComponent(name + ".md")) == nil)
    }

    /// 処理の一覧は 200 件で整理されるが、履歴はファイルから作るので減らない。1,000 件（6,000 ファイル）で時間も見る。
    @Test func listsAThousandMeetings() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        for index in 0..<1_000 {
            try box.add("会議\(index)", at: LibraryFixture.start.addingTimeInterval(Double(index) * 60), size: 1)
        }
        var snapshot = LibrarySnapshot()
        let time = try ContinuousClock().measure { snapshot = try box.library.scan() }
        #expect(snapshot.meetings.count == 1_000)
        #expect(snapshot.total.files == 6_000)
        print("履歴 1,000 件の一覧: \(time)")
        // 目標は 1 秒。ほかのテストと重なるので、判定には余裕を持たせる。
        #expect(time < .seconds(5))
    }
}
