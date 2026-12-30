import Foundation
import MinutesCore
import Testing
import os

@testable import MinutesPipeline

/// ゴミ箱の代わりに、一時フォルダの中へ移す。
private final class FakeTrash: Sendable {
    let folder: URL
    private let state = OSAllocatedUnfairLock(initialState: [String]())
    /// この名前の終わりのファイルでは失敗する。
    let failing: String?
    let error: CocoaError

    init(in root: URL, failing: String? = nil, error: CocoaError = CocoaError(.fileWriteNoPermission)) throws {
        folder = root.appendingPathComponent("trash")
        self.failing = failing
        self.error = error
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    var moved: [String] { state.withLock { $0 } }

    func move(_ url: URL) throws {
        if let failing, url.lastPathComponent.hasSuffix(failing) { throw error }
        try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(url.lastPathComponent))
        state.withLock { $0.append(url.lastPathComponent) }
    }
}

@Suite struct MeetingTrashTests {
    private func trash(_ box: LibraryFixture, _ fake: FakeTrash) -> MeetingTrash {
        MeetingTrash(library: box.library, trash: { try fake.move($0) })
    }

    @Test func movesOnlyTheRecordings() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例")
        // 名前の前の方が同じ、別の会議と別の種類のファイル。
        let similar = try box.add("定例", kinds: [.appAudio])
        let extra = box.output.recordingsDirectory.appendingPathComponent(name + "_app.wav.bak")
        try Data(count: 1).write(to: extra)
        let fake = try FakeTrash(in: box.root)
        let service = trash(box, fake)
        let plan = try service.plan(.recordings, name: name)
        #expect(plan.files.map(\.kind) == [.appAudio, .micAudio, .mixAudio])
        #expect(plan.remaining == [.minutes, .transcript, .metadata])
        #expect(plan.total.bytes == 300)
        // 計画を作っただけでは動かさない。
        #expect(fake.moved.isEmpty)
        let outcome = service.execute(plan)
        #expect(outcome.failure == nil)
        #expect(outcome.moved == MeetingFileKind.recordings)
        #expect(fake.moved == [name + "_app.wav", name + "_mic.wav", name + "_mix.wav"])
        for kind in [MeetingFileKind.minutes, .transcript, .metadata] { #expect(box.exists(kind, name)) }
        #expect(box.exists(.appAudio, similar))
        #expect(FileManager.default.fileExists(atPath: extra.path))
    }

    /// 会議を移すと、文字起こしも管理情報も残らない。
    @Test func movesTheWholeMeeting() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例")
        let other = try box.add("定例")
        let fake = try FakeTrash(in: box.root)
        let service = trash(box, fake)
        let plan = try service.plan(.meeting, name: name)
        #expect(Set(plan.files.map(\.kind)) == Set(MeetingFileKind.allCases))
        #expect(plan.remaining.isEmpty)
        #expect(service.execute(plan).failure == nil)
        #expect(fake.moved.count == MeetingFileKind.allCases.count)
        #expect(box.library.meeting(named: name) == nil)
        #expect(try box.library.scan().meetings.map(\.name.text) == [other])
        #expect(try box.library.scan().metadata.files == 1)
        #expect(throws: TrashRefusal.nothing) { try service.plan(.meeting, name: name) }
        // 戻したら、また同じ会議として見える。
        try FileManager.default.moveItem(
            at: fake.folder.appendingPathComponent(name + ".md"), to: box.url(.minutes, name))
        #expect(box.library.meeting(named: name)?.document?.kind == .minutes)
    }

    /// 前に録音と議事録だけを移して、文字起こしが残っている会議も片付けられる。
    @Test(arguments: [[MeetingFileKind.transcript, .metadata], [.transcript]])
    func movesALeftoverTranscript(_ kinds: [MeetingFileKind]) throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例", kinds: kinds)
        let fake = try FakeTrash(in: box.root)
        let service = trash(box, fake)
        let outcome = service.execute(try service.plan(.meeting, name: name))
        #expect(outcome.failure == nil)
        #expect(Set(outcome.moved) == Set(kinds))
        #expect(try box.library.scan().total.files == 0)
    }

    /// 途中で止まっても、読む文書が残るので一覧から消えず、もう一度移せる。
    @Test(arguments: ["_app.wav", "_meta.json", ".txt", ".md"])
    func keepsTheMeetingVisibleAfterAFailure(_ failing: String) throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例")
        let service = trash(box, try FakeTrash(in: box.root, failing: failing))
        let outcome = service.execute(try service.plan(.meeting, name: name))
        #expect(outcome.failure == .noPermission)
        #expect(try box.library.scan().meetings.first?.document?.kind == .minutes)
        let again = trash(box, try FakeTrash(in: box.root.appendingPathComponent("again")))
        #expect(again.execute(try again.plan(.meeting, name: name)).failure == nil)
        #expect(try box.library.scan().total.files == 0)
    }

    @Test func stopsAtTheFirstFailure() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例")
        let fake = try FakeTrash(in: box.root, failing: "_mic.wav")
        let service = trash(box, fake)
        let outcome = service.execute(try service.plan(.recordings, name: name))
        #expect(outcome.moved == [.appAudio])
        #expect(outcome.failure == .noPermission)
        #expect(box.exists(.micAudio, name))
        #expect(box.exists(.mixAudio, name))
    }

    @Test func reportsVolumesWithoutATrash() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例")
        let fake = try FakeTrash(in: box.root, failing: ".md", error: CocoaError(.featureUnsupported))
        let service = trash(box, fake)
        #expect(service.execute(try service.plan(.meeting, name: name)).failure == .unsupported)
        #expect(box.exists(.minutes, name))
    }

    /// 確認の画面を出している間の変化。どれでも、1 つも移さない。
    enum Change: CaseIterable { case edited, replaced, removed, added, renamed, linked, folderReplaced, rootReplaced }

    @Test(arguments: Change.allCases, [TrashKind.recordings, .meeting])
    func refusesWhenAnythingChanged(_ change: Change, _ kind: TrashKind) throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例", kinds: [.minutes, .transcript, .appAudio, .micAudio, .metadata])
        let fake = try FakeTrash(in: box.root.appendingPathComponent("unused"))
        let service = trash(box, fake)
        let plan = try service.plan(kind, name: name)
        let files = FileManager.default
        let mic = box.url(.micAudio, name)
        switch change {
        case .edited: try Data(count: 101).write(to: mic)
        case .replaced:
            try files.removeItem(at: mic)
            try Data(count: 100).write(to: mic)
        case .removed: try files.removeItem(at: mic)
        case .added: try Data(count: 1).write(to: box.url(.mixAudio, name))
        case .renamed: try files.moveItem(at: mic, to: box.url(.micAudio, name + "x"))
        case .linked:
            let moved = box.root.appendingPathComponent("elsewhere.wav")
            try files.moveItem(at: mic, to: moved)
            try files.createSymbolicLink(at: mic, withDestinationURL: moved)
        case .folderReplaced:
            let recordings = box.output.recordingsDirectory
            let moved = box.root.appendingPathComponent("moved")
            try files.moveItem(at: recordings, to: moved)
            try files.createSymbolicLink(at: recordings, withDestinationURL: moved)
        case .rootReplaced:
            let moved = box.root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            try files.moveItem(at: box.root, to: moved)
            defer { try? files.removeItem(at: moved) }
            try files.createDirectory(at: box.root, withIntermediateDirectories: true)
            for folder in ["protocols", "recordings"] {
                try files.moveItem(
                    at: moved.appendingPathComponent(folder), to: box.root.appendingPathComponent(folder))
            }
        }
        let outcome = service.execute(plan)
        #expect(outcome.moved.isEmpty)
        #expect(outcome.failure != nil)
        #expect(fake.moved.isEmpty)
    }

    @Test func refusesLinksHardLinksAndUnverifiedFiles() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let files = FileManager.default
        let service = trash(box, try FakeTrash(in: box.root))
        let original = box.root.appendingPathComponent("原音.wav")
        try Data(count: 10).write(to: original)
        let linked = try box.add("リンク", kinds: [.minutes])
        try files.createSymbolicLink(at: box.url(.appAudio, linked), withDestinationURL: original)
        #expect(throws: TrashRefusal.notRegular) { try service.plan(.recordings, name: linked) }
        let hard = try box.add("ハードリンク", kinds: [.minutes])
        try files.linkItem(at: original, to: box.url(.appAudio, hard))
        #expect(throws: TrashRefusal.notRegular) { try service.plan(.recordings, name: hard) }
        // 名前の形が合うだけの、単独のファイル。
        let alone = try box.add("単独", kinds: [.appAudio])
        #expect(throws: TrashRefusal.unverifiedOrigin) { try service.plan(.recordings, name: alone) }
        #expect(throws: TrashRefusal.unverifiedOrigin) { try service.plan(.meeting, name: alone) }
        let foreignText = try box.add("ほかのテキスト", kinds: [.transcript])
        try Data("メモ [00:00] です".utf8).write(to: box.url(.transcript, foreignText))
        #expect(throws: TrashRefusal.unverifiedOrigin) { try service.plan(.meeting, name: foreignText) }
        let foreign = try box.add("ほかのアプリ", kinds: [.minutes])
        try Data("# メモ".utf8).write(to: box.url(.minutes, foreign))
        #expect(throws: TrashRefusal.unverifiedOrigin) { try service.plan(.meeting, name: foreign) }
        let own = try box.add("議事録だけ", kinds: [.minutes])
        #expect(try service.plan(.meeting, name: own).files.count == 1)
        #expect(throws: TrashRefusal.nothing) { try service.plan(.recordings, name: own) }
        #expect(throws: TrashRefusal.nothing) { try service.plan(.recordings, name: "../../\(own)") }
    }

    /// アプリとコマンド版の書き込みと、同じロックを使う。
    @Test func waitsForNoOneWhileTheFolderIsBusy() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let name = try box.add("定例")
        let fake = try FakeTrash(in: box.root)
        let service = trash(box, fake)
        let plan = try service.plan(.meeting, name: name)
        do {
            let lease = try #require(try box.output.lease())
            defer { withExtendedLifetime(lease) {} }
            let outcome = service.execute(plan)
            #expect(outcome.failure == .busy)
            #expect(box.exists(.minutes, name))
        }
        // 放したら、同じ計画のまま移せる。
        #expect(service.execute(plan).failure == nil)
    }

    @Test func writersWaitForTheTrash() async throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let output = box.output
        let lease = OSAllocatedUnfairLock(initialState: try output.lease())
        #expect(lease.withLock { $0 != nil })
        let writer = Task.detached { try output.saveTranscript("[00:00] A: はい", name: "架空") }
        try await Task.sleep(for: .milliseconds(150))
        let url = output.protocolsDirectory.appendingPathComponent("架空.txt")
        #expect(!FileManager.default.fileExists(atPath: url.path))
        lease.withLock { $0 = nil }
        _ = try await writer.value
        #expect(FileManager.default.fileExists(atPath: url.path))
        // 書き終えたら放す。
        #expect(try output.lease() != nil)
    }

    @Test func missingFolderIsRefused() throws {
        let box = try LibraryFixture()
        let name = try box.add("定例")
        let service = MeetingTrash(library: box.library, trash: { _ in Issue.record("移してはいけない") })
        let plan = try service.plan(.meeting, name: name)
        box.remove()
        #expect(throws: TrashRefusal.folderUnavailable) { try service.plan(.meeting, name: name) }
        #expect(service.execute(plan).moved.isEmpty)
    }
}

@Suite struct OutputProtectionTests {
    private func entry(_ id: UUID, _ state: String) -> String {
        """
        {"spec":{"id":"\(id.uuidString)","title":"架空","enqueuedAt":0,"audio":{"single":{"_0":"file:///tmp/x.wav"}}},"state":\(state)}
        """
    }

    @Test func protectsUnfinishedMeetingsByIDEvenAfterRenaming() throws {
        let box = try LibraryFixture()
        defer { box.remove() }
        let (busy, done) = (UUID(), UUID())
        let before = try box.add("会議", id: busy)
        let after = try box.add("決まった名前", id: busy)
        let finished = try box.add("終わった会議", id: done)
        let protection = OutputProtection.pending([OutputNaming.shortID(busy)])
        for name in [before, after] {
            let meeting = try #require(box.library.meeting(named: name))
            #expect(protection.refusal(for: meeting) == .processing)
            #expect(protection.isProcessing(meeting))
        }
        let other = try #require(box.library.meeting(named: finished))
        #expect(protection.refusal(for: other) == nil)
        #expect(protection.adding([done]).refusal(for: other) == .processing)
        #expect(OutputProtection.unknown.refusal(for: other) == .unknownState)
        #expect(OutputProtection.unknown.adding([done]) == .unknown)
        #expect(!OutputProtection.unknown.isProcessing(other))
    }

    @Test func readsTheSavedQueueWithoutStartingIt() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("jobs.json")
        // 一覧がまだ無ければ、処理中の会議も無い。
        #expect(JobQueue.savedProtection(at: file) == .pending([]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: file)
        #expect(JobQueue.savedProtection(at: file) == .unknown)
    }
}
