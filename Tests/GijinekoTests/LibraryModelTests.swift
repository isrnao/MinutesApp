import AppKit
import Foundation
import MinutesCore
import Testing
import os

@testable import Gijineko
@testable import MinutesPipeline

@MainActor
@Suite(.serialized) struct LibraryModelTests {
    /// 呼ばれた数を、スレッドをまたいで数える。
    final class Counter: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: 0)
        var value: Int { state.withLock { $0 } }
        func add() { state.withLock { $0 += 1 } }
    }

    /// 一時フォルダの会議と、ゴミ箱と確認だけを差し替えた画面の状態。
    @MainActor final class Rig {
        let box: SampleFolder
        let scans = Counter()
        /// 読み終えた本文の数。
        let reads = Counter()
        let model: LibraryModel
        let engine = FakeEngine()
        let watches = FakeWatches()
        var answers = true
        var asked: [TrashPlan] = []
        /// 処理の様子を調べた数。読み直しが終わったことを、時間ではなくこれで知る。
        var protectionChecks = 0
        var protection = OutputProtection.pending([])
        var removedDocuments: [URL] = []
        var beforeAnswer: (@MainActor () async -> Void)?

        init(
            failing: String? = nil, unplayable: [MeetingFileKind: AudioProblem] = [:],
            scanGate: TestGate = TestGate(open: true), slow: (title: String, gate: TestGate)? = nil
        ) throws {
            box = try SampleFolder()
            let trashFolder = box.root.appendingPathComponent("trash")
            try FileManager.default.createDirectory(at: trashFolder, withIntermediateDirectories: true)
            var environment = LibraryModel.Environment()
            environment.refreshDelay = .milliseconds(20)
            environment.scan = { [scans] root in
                scans.add()
                await scanGate.wait()
                return try await LibraryIO.run { try MeetingLibrary(root: root).scan(isCancelled: $0) }
            }
            environment.read = { [reads] url, kind in
                if let slow, url.lastPathComponent.contains(slow.title) { await slow.gate.wait() }
                defer { reads.add() }
                return await MinutesPreview.read(url, as: kind)
            }
            environment.execute = { root, plan in
                MeetingTrash(library: MeetingLibrary(root: root)) { url in
                    if let failing, url.lastPathComponent.hasSuffix(failing) {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    try FileManager.default.moveItem(
                        at: url, to: trashFolder.appendingPathComponent(url.lastPathComponent))
                }.execute(plan)
            }
            var sound = PlaybackModel.Environment()
            sound.makeEngine = { [engine] in engine }
            sound.duration = { file in unplayable[file.kind].map { .failure($0) } ?? .success(100) }
            sound.watchOutput = { [watches] _ in watches.add() }
            sound.watchAway = { [watches] _ in watches.add() }
            model = LibraryModel(environment: environment, playback: PlaybackModel(environment: sound))
            model.currentProtection = { [weak self] in
                self?.protectionChecks += 1
                return self?.protection ?? .unknown
            }
            model.documentRemoved = { [weak self] in self?.removedDocuments.append($0) }
            model.confirm = { [weak self] plan in
                guard let self else { return false }
                self.asked.append(plan)
                await self.beforeAnswer?()
                return self.answers
            }
            model.setRoot(box.root)
        }

        func openList() async throws {
            model.openList()
            try await waitUntil { self.model.listing == .ready }
        }

        func select(_ name: String) async throws {
            model.selection = try #require(model.meetings.first { $0.name.text == name }).id
            try await loaded()
        }

        func loaded() async throws {
            try await waitUntil {
                if case .loading = self.model.document { return false }
                return true
            }
        }

        func openPreview(_ name: String) async throws {
            let url = box.url(.minutes, name)
            model.open(try #require(await MinutesPreview.read(url)), at: url)
        }

        var text: String? {
            if case .text(let document) = model.document { return document.text.string }
            return nil
        }
    }

    // MARK: 開く

    @Test func previewShowsTheTextFirstAndNeverScans() async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        let name = try rig.box.add("定例")
        try rig.box.add("別の会", minute: 5)
        try await rig.openPreview(name)
        #expect(rig.text?.hasSuffix(SampleFolder.transcript) == true)
        #expect(!rig.model.showsSidebar)
        try await waitUntil { rig.model.meeting != nil }
        #expect(rig.model.title == "定例")
        try await waitUntil { rig.model.playback.canPlay }
        rig.model.refreshSoon()
        try await waitUntil { rig.protectionChecks == 1 }
        #expect(rig.scans.value == 0)
        #expect(rig.engine.loads == 0)
        // 一覧を出しても、同じ会議を選んだまま。本文も差し替えない。
        guard case .text(let before) = rig.model.document else { return }
        rig.model.playback.play()
        try await rig.openList()
        #expect(rig.scans.value == 1)
        #expect(rig.model.meeting?.name.text == name)
        #expect(rig.model.selection == rig.model.meeting?.id)
        #expect(rig.engine.isPlaying)
        guard case .text(let after) = rig.model.document else { return }
        #expect(before === after)
        rig.model.close()
        #expect(rig.model.meetings.isEmpty)
        #expect(rig.model.meeting == nil)
        #expect(rig.engine.url == nil)
        #expect(rig.watches.active == 0)
    }

    @Test func listStartsAtTheLatestReadableMeeting() async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        try rig.box.add("古い", minute: 0)
        let latest = try rig.box.add("新しい", minute: 5)
        try rig.box.add("録音だけの最新", minute: 9, kinds: [.mixAudio])
        try await rig.openList()
        try await rig.loaded()
        #expect(rig.model.meeting?.name.text == latest)
        #expect(rig.model.meetings.map(\.title) == ["録音だけの最新", "新しい", "古い"])
        #expect(!rig.engine.isPlaying)
    }

    @Test func showsTranscriptOrRecordingWhenMinutesAreMissing() async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        let text = try rig.box.add("文字だけ", minute: 1, kinds: [.transcript])
        let audio = try rig.box.add("音だけ", minute: 2, kinds: [.mixAudio, .metadata])
        let broken = try rig.box.add("読めない", minute: 3, kinds: [.minutes])
        try Data([0xFF, 0xFE, 0xFF]).write(to: rig.box.url(.minutes, broken))
        try await rig.openList()
        try await rig.select(text)
        #expect(rig.text == "文字起こし\n\n" + SampleFolder.transcript)
        try await rig.select(audio)
        guard case .audioOnly = rig.model.document else {
            Issue.record("録音だけの表示にならない")
            return
        }
        try await rig.select(broken)
        guard case .failed(.unreadable) = rig.model.document else {
            Issue.record("読めない理由を出さない")
            return
        }
    }

    @Test func explainsMissingFolders() async throws {
        let rig = try Rig()
        rig.model.setRoot(nil)
        rig.model.openList()
        try await waitUntil { rig.model.listing == .notChosen }
        rig.model.setRoot(rig.box.root)
        try await waitUntil { rig.model.listing == .ready }
        #expect(rig.model.meetings.isEmpty)
        // 外れたディスクを、空の履歴として見せない。
        try rig.box.add("定例")
        await rig.model.refresh()
        #expect(rig.model.meetings.count == 1)
        rig.box.remove()
        await rig.model.refresh()
        #expect(rig.model.listing == .failed(.missing))
        #expect(rig.model.meetings.isEmpty)
        #expect(!rig.model.playback.canPlay)
    }

    // MARK: 選択を保つ

    @Test func sortingAndRefreshingKeepTheSelection() async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        let small = try rig.box.add("小さい", minute: 5, audio: Data(count: 10))
        try rig.box.add("大きい", minute: 1, audio: Data(count: 1_000))
        try await rig.openList()
        try await rig.select(small)
        try await waitUntil { rig.model.playback.canPlay }
        rig.model.playback.play()
        rig.model.order = .largestRecording
        #expect(rig.model.meetings.map(\.title) == ["大きい", "小さい"])
        // 新しい会議が増えても、選択は移さない。
        try rig.box.add("もっと新しい", minute: 9)
        await rig.model.refresh()
        #expect(rig.model.meetings.count == 3)
        #expect(rig.model.meeting?.name.text == small)
        #expect(rig.engine.isPlaying)
    }

    @Test func followsAMeetingRenamedByTheApp() async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        let id = UUID()
        let old = try rig.box.add("会議", id: id, kinds: [.transcript, .mixAudio, .metadata])
        try rig.box.add("ほかの会", minute: 3)
        try await rig.openList()
        try await rig.select(old)
        try await waitUntil { rig.model.playback.canPlay }
        rig.model.playback.play()
        rig.protection = .pending([OutputNaming.shortID(id)])
        await rig.model.refresh()
        #expect(rig.model.refusal(for: .recordings) == .processing)
        #expect(rig.model.refusal(for: .meeting) == .processing)
        let new = OutputNaming.basename(title: "決まった名前", start: SampleFolder.start, id: id)
        for kind in [MeetingFileKind.transcript, .mixAudio, .metadata] {
            try FileManager.default.moveItem(at: rig.box.url(kind, old), to: rig.box.url(kind, new))
        }
        rig.protection = .pending([])
        await rig.model.refresh()
        #expect(rig.model.meeting?.name.text == new)
        #expect(rig.model.refusal(for: .recordings) == nil)
        #expect(rig.engine.isPlaying)
    }

    @Test func movesToTheNeighborOnlyWhenTheMeetingIsGone() async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        let names = try (0..<3).map { try rig.box.add("会\($0)", minute: $0, kinds: [.minutes]) }
        try await rig.openList()
        try await rig.select(names[1])
        try FileManager.default.removeItem(at: rig.box.url(.minutes, names[1]))
        await rig.model.refresh()
        #expect(rig.model.meeting?.name.text == names[0])
        try FileManager.default.removeItem(at: rig.box.url(.minutes, names[0]))
        await rig.model.refresh()
        #expect(rig.model.meeting?.name.text == names[2])
        try FileManager.default.removeItem(at: rig.box.url(.minutes, names[2]))
        await rig.model.refresh()
        #expect(!rig.model.hasSelection)
    }

    @Test func lateScanOfTheOldFolderIsDropped() async throws {
        let gate = TestGate()
        let rig = try Rig(scanGate: gate)
        let other = try SampleFolder()
        defer {
            rig.box.remove()
            other.remove()
        }
        try rig.box.add("前の保存先")
        try other.add("今の保存先")
        rig.model.openList()
        try await waitUntil { rig.scans.value == 1 }
        rig.model.setRoot(other.root)
        try await waitUntil { rig.scans.value == 2 }
        await gate.open()
        try await waitUntil { rig.model.listing == .ready }
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.model.meetings.map(\.title) == ["今の保存先"])
    }

    /// 別の会議を選び直したら、先に始めて遅れた本文で上書きしない。
    @Test func lateDocumentOfTheFormerSelectionIsDropped() async throws {
        let gate = TestGate()
        let rig = try Rig(slow: ("遅い", gate))
        defer { rig.box.remove() }
        let slow = try rig.box.add("遅い", minute: 1)
        let fast = try rig.box.add("速い", minute: 5)
        try await rig.openList()
        try await rig.loaded()
        rig.model.selection = try #require(rig.model.meetings.first { $0.name.text == slow }).id
        #expect(rig.text == nil)
        try await rig.select(fast)
        #expect(rig.text?.hasPrefix("速い") == true)
        await gate.open()
        try await waitUntil { rig.reads.value == 3 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.text?.hasPrefix("速い") == true)
        #expect(rig.model.meeting?.name.text == fast)
    }

    @Test func nearbyRefreshesAreCombined() async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        try rig.box.add("定例")
        try await rig.openList()
        let before = rig.scans.value
        for _ in 0..<10 { rig.model.refreshSoon() }
        try await waitUntil { rig.scans.value > before }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.scans.value == before + 1)
        // 閉じたあとは調べない。
        rig.model.refreshSoon()
        rig.model.close()
        rig.model.refreshSoon()
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.scans.value == before + 1)
    }

    @Test func oldFolderIsReadOnly() async throws {
        let rig = try Rig()
        let old = try SampleFolder()
        defer {
            rig.box.remove()
            old.remove()
        }
        let name = try old.add("前の保存先の会議")
        let url = old.url(.minutes, name)
        rig.model.open(try #require(await MinutesPreview.read(url)), at: url)
        try await waitUntil { rig.model.meeting != nil }
        #expect(rig.model.isFromPreviousFolder)
        #expect(rig.model.refusal(for: .recordings) == .folderUnavailable)
        await rig.model.trash(.recordings)
        #expect(rig.asked.isEmpty)
        try await waitUntil { rig.model.playback.canPlay }
    }

    // MARK: ゴミ箱

    @Test func trashingRecordingsReleasesThePlayerAndKeepsTheText() async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        let name = try rig.box.add("定例")
        try await rig.openList()
        try await rig.loaded()
        try await waitUntil { rig.model.playback.canPlay }
        rig.model.playback.play()
        // 取り消したら、同じ位置で待つ。
        rig.engine.currentTime = 21
        rig.answers = false
        rig.beforeAnswer = { #expect(!rig.engine.isPlaying) }
        await rig.model.trash(.recordings)
        #expect(rig.asked.count == 1)
        #expect(rig.model.playback.position == 21)
        #expect(rig.model.playback.phase == .paused)
        #expect(rig.model.message == nil)
        #expect(rig.model.meeting?.recordings.count == 3)
        rig.answers = true
        await rig.model.trash(.recordings)
        #expect(rig.engine.url == nil)
        #expect(rig.model.meeting?.name.text == name)
        #expect(rig.model.meeting?.recordings.isEmpty == true)
        #expect(rig.model.snapshot.recordings.bytes == 0)
        #expect(!rig.model.playback.canPlay)
        #expect(!rig.model.playback.canJump)
        #expect(rig.text != nil)
        #expect(rig.model.message == .init(text: "「定例」の録音をゴミ箱に移しました。"))
        #expect(rig.removedDocuments.isEmpty)
        #expect(rig.model.refusal(for: .recordings) == .nothing)
        #expect(!rig.model.isTrashing)
        // Finder で戻したら、読み直しで戻る。
        for kind in MeetingFileKind.recordings {
            let file = rig.box.url(kind, name)
            try FileManager.default.moveItem(
                at: rig.box.root.appendingPathComponent("trash/" + file.lastPathComponent), to: file)
        }
        await rig.model.refresh()
        #expect(rig.model.meeting?.recordings.count == 3)
        try await waitUntil { rig.model.playback.canPlay }
    }

    /// 録音・文字起こしも一緒に移り、隣の会議へ進む。一覧を出していなくても、ほかに会議が無くても。
    @Test(arguments: [true, false], [true, false])
    func trashingTheMeetingLeavesNothing(showsList: Bool, hasNeighbor: Bool) async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        let other = hasNeighbor ? try rig.box.add("残る会") : nil
        let name = try rig.box.add("定例", minute: 5)
        if showsList { try await rig.openList() } else { try await rig.openPreview(name) }
        try await waitUntil { rig.model.playback.canPlay }
        #expect(rig.model.meeting?.name.text == name)
        rig.model.playback.play()
        await rig.model.trash(.meeting)
        #expect(!rig.engine.isPlaying)
        #expect(Set(rig.removedDocuments) == [rig.box.url(.minutes, name), rig.box.url(.transcript, name)])
        #expect(rig.model.meeting?.name.text == other)
        #expect(rig.model.snapshot.total.files == (hasNeighbor ? MeetingFileKind.allCases.count : 0))
        #expect(rig.model.message == .init(text: "「定例」の議事録と録音をゴミ箱に移しました。"))
        if !hasNeighbor {
            #expect(rig.text == nil)
            #expect(!rig.model.playback.canPlay)
        }
        rig.model.playback.unload()
    }

    /// 移せなかったら、同じ会議の同じ位置で待つ。
    @Test func refusedMeetingKeepsThePosition() async throws {
        let rig = try Rig(failing: "_相手側.wav")
        defer { rig.box.remove() }
        try rig.box.add("定例")
        try await rig.openList()
        try await waitUntil { rig.model.playback.canPlay }
        rig.model.playback.seek(to: 42)
        await rig.model.trash(.meeting)
        #expect(rig.model.message?.isProblem == true)
        #expect(rig.model.meeting?.files.count == MeetingFileKind.allCases.count)
        #expect(rig.model.playback.position == 42)
        #expect(rig.removedDocuments.isEmpty)
        rig.model.playback.play()
        #expect(rig.engine.seeks == [42])
        rig.model.playback.unload()
    }

    @Test func partialFailureReportsWhatIsLeft() async throws {
        let rig = try Rig(failing: "_マイク.wav")
        defer { rig.box.remove() }
        try rig.box.add("定例")
        try await rig.openList()
        await rig.model.trash(.recordings)
        #expect(rig.model.meeting?.recordings.map(\.kind) == [.micAudio, .mixAudio])
        #expect(rig.model.snapshot.recordings.files == 2)
        let message = try #require(rig.model.message)
        #expect(message.text == "3ファイル中1件を移しました。マイク音声、ミックスは残っています（ファイルを移す権限がありません）。")
        #expect(message.reveals == [.micAudio, .mixAudio])
        #expect(!rig.engine.isPlaying)
    }

    @Test func lastFileMovesToTheNeighbor() async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        let other = try rig.box.add("残る会", minute: 0, kinds: [.minutes])
        let only = try rig.box.add("議事録だけ", minute: 5, kinds: [.minutes, .metadata])
        try await rig.openList()
        try await rig.select(only)
        await rig.model.trash(.meeting)
        #expect(rig.model.meeting?.name.text == other)
        #expect(rig.model.message?.text == "「議事録だけ」の議事録をゴミ箱に移しました。")
        #expect(rig.model.snapshot.metadata.files == 0)
    }

    /// 確認の画面を出している間に起きること。どれでも移さない。
    enum Interruption: CaseIterable { case folderChanged, closed, processing, unknown, anotherMeeting, edited }

    @Test(arguments: Interruption.allCases) func confirmationIsDiscarded(_ interruption: Interruption) async throws {
        let rig = try Rig()
        let other = try SampleFolder()
        defer {
            rig.box.remove()
            other.remove()
        }
        let id = UUID()
        let name = try rig.box.add("定例", minute: 5, id: id)
        let second = try rig.box.add("別の会", minute: 1)
        try await rig.openList()
        try await rig.select(name)
        var dismissed = 0
        rig.model.dismissConfirmation = { dismissed += 1 }
        rig.beforeAnswer = {
            // 確認の間は、もう一度押しても重ならない。
            await rig.model.trash(.meeting)
            switch interruption {
            case .folderChanged: rig.model.setRoot(other.root)
            case .closed: rig.model.close()
            case .processing: rig.protection = .pending([OutputNaming.shortID(id)])
            case .unknown: rig.protection = .unknown
            case .anotherMeeting: try? await rig.openPreview(second)
            case .edited: try? Data("書き足した".utf8).write(to: rig.box.url(.mixAudio, name))
            }
        }
        await rig.model.trash(.recordings)
        #expect(rig.asked.count == 1)
        for kind in MeetingFileKind.allCases {
            #expect(FileManager.default.fileExists(atPath: rig.box.url(kind, name).path))
        }
        #expect(!rig.model.isTrashing)
        switch interruption {
        case .folderChanged, .closed, .anotherMeeting: #expect(dismissed > 0)
        case .processing, .unknown, .edited: #expect(rig.model.message?.isProblem == true)
        }
        rig.model.close()
    }

    @Test func processingMeetingsAreNeverAsked() async throws {
        let rig = try Rig()
        defer { rig.box.remove() }
        let id = UUID()
        try rig.box.add("定例", id: id)
        rig.protection = .unknown
        try await rig.openList()
        #expect(rig.model.refusal(for: .meeting) == .unknownState)
        await rig.model.trash(.meeting)
        rig.protection = .pending([OutputNaming.shortID(id)])
        await rig.model.updateProtection()
        #expect(rig.model.refusal(for: .meeting) == .processing)
        await rig.model.trash(.meeting)
        #expect(rig.asked.isEmpty)
        #expect(rig.model.meeting?.document?.kind == .minutes)
    }
}

@MainActor
@Suite struct LibraryTextTests {
    @Test func confirmationDescribesTheActualFiles() throws {
        let box = try SampleFolder()
        defer { box.remove() }
        let service = MeetingTrash(library: box.library, trash: { _ in })
        let full = try box.add("プロダクト定例", audio: Data(count: 115_200_000 / 1_000))
        let recordings = try service.plan(.recordings, name: full)
        #expect(recordings.question == "「プロダクト定例」の録音だけをゴミ箱に移しますか？")
        #expect(recordings.details.contains("346 KB"))
        #expect(recordings.details.contains("空き容量は増えません"))
        #expect(!recordings.details.contains("一覧"))
        #expect(recordings.items.map(\.name) == ["議事録", "文字起こし", "録音（3件）", "管理情報"])
        #expect(recordings.items.map(\.isMoving) == [false, false, true, false])
        #expect(recordings.items[2].size == "346 KB")
        let meeting = try service.plan(.meeting, name: full)
        #expect(meeting.question == "「プロダクト定例」の議事録と録音をゴミ箱に移しますか？")
        #expect(meeting.details.contains("一覧からも消えます"))
        #expect(meeting.items.map(\.name) == recordings.items.map(\.name))
        #expect(meeting.items.map(\.isMoving) == [true, true, true, true])
        let left = try service.plan(.meeting, name: try box.add("残り", kinds: [.transcript, .metadata]))
        #expect(left.question == "「残り」の文字起こしをゴミ箱に移しますか？")
        #expect(left.items.map(\.name) == ["文字起こし", "管理情報"])
        let bare = try service.plan(.meeting, name: try box.add("議事録だけ", kinds: [.minutes]))
        #expect(bare.question == "「議事録だけ」の議事録をゴミ箱に移しますか？")
        #expect(bare.items.map(\.name) == ["議事録"])
    }

    @Test func formatsSizesAndTimes() {
        #expect(LibraryText.bytes(345_600_000) == "345.6 MB")
        #expect(LibraryText.bytes(8_300_000_000) == "8.3 GB")
        #expect(LibraryText.clock(750, long: false) == "12:30")
        #expect(LibraryText.clock(750, long: true) == "0:12:30")
        #expect(LibraryText.clock(3_661.9, long: true) == "1:01:01")
        #expect(LibraryText.clock(.nan, long: false) == "00:00")
        #expect(LibraryText.spoken(750) == "12分30秒")
        #expect(LibraryText.spoken(3_600) == "1時間")
        #expect(LibraryText.spoken(0) == "0秒")
        var total = ByteTotal()
        total.bytes = 1_000_000
        (total.files, total.unknown) = (3, 1)
        #expect(LibraryText.total(total) == "確認済み 1 MB＋未確認 1件")
        (total.files, total.unknown) = (1, 1)
        #expect(LibraryText.total(total) == "不明")
        let tokyo = TimeZone(secondsFromGMT: 9 * 3600)!
        let now = SampleFolder.start.addingTimeInterval(86_400)
        #expect(LibraryText.date(SampleFolder.start, now: now, timeZone: tokyo) == "12月28日 10:00")
        #expect(
            LibraryText.date(SampleFolder.start, now: now.addingTimeInterval(400 * 86_400), timeZone: tokyo)
                .hasPrefix("2026年12月28日"))
    }

    @Test func rowsDescribeWhatIsLeft() throws {
        let box = try SampleFolder()
        defer { box.remove() }
        func state(_ kinds: [MeetingFileKind], processing: Bool = false) throws -> String? {
            LibraryText.state(of: try box.meeting(try box.add("会", kinds: kinds)), isProcessing: processing)
        }
        #expect(try state([.minutes, .mixAudio]) == nil)
        #expect(try state([.minutes]) == "録音なし")
        #expect(try state([.transcript, .mixAudio]) == "文字起こしのみ")
        #expect(try state([.appAudio]) == "録音のみ")
        #expect(try state([.transcript], processing: true) == "作成中")
        let full = try box.meeting(try box.add("定例"))
        #expect(LibraryText.spokenRow(full, isProcessing: false).hasPrefix("定例、"))
        #expect(LibraryText.spokenRow(full, isProcessing: false).hasSuffix("、議事録と文字起こしと録音あり、録音 300バイト"))
    }
}
