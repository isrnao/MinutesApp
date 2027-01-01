import Foundation
import MinutesAudio
import MinutesCore
import MinutesPipeline
import Observation
import Testing
import os

@testable import Gijineko
@testable import MinutesRuntime

/// 会議の録音と、再生・試聴の音を重ねない。
@MainActor
@Suite(.serialized) struct RecordingSoundTests {
    /// 仕上げを待たせられる録音。
    final class FakeRecording: RecordingControl, @unchecked Sendable {
        let new: (id: UUID, directory: URL, name: String, start: Date)
        let finishing = DispatchSemaphore(value: 0)
        var hasMeetingAudio = true
        var meetingAudioCaptureLost = false
        var microphoneCaptureLost = false
        var isFailingToSave = false
        let sourceChecks = OSAllocatedUnfairLock(initialState: 0)
        var interruptedMeetingAudio = false
        var interruptedMicrophone = false
        init(_ new: AppModel.NewRecording) { self.new = (new.id, new.directory, new.name, new.startedAt) }
        func restartCaptures() {}
        func includeNewSources() { sourceChecks.withLock { $0 += 1 } }
        func discard() { finishing.wait() }
        func finish(at date: Date) -> FinishedRecording {
            finishing.wait()
            let files = RecordingFiles(directory: new.directory, name: new.name)
            var warnings: [MeetingWarning] = []
            if interruptedMeetingAudio { warnings.append(.otherSideRebuildFailed) }
            if interruptedMicrophone { warnings.append(.microphoneRebuildFailed) }
            return FinishedRecording(
                id: new.id, files: files,
                metadata: RecordingMetadata(
                    title: "会議", appName: "架空", startedAt: new.start, stoppedAt: date, micDelaySeconds: 0,
                    files: files), warnings: warnings)
        }
    }

    @MainActor private struct Rig {
        let model: AppModel
        let suite: String
        let folder: URL

        init(_ makeSession: @escaping AppModel.MakeSession) throws {
            suite = UUID().uuidString
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            model = AppModel(
                settings: AppSettings(defaults: try #require(UserDefaults(suiteName: suite))), dataDirectory: folder,
                makeSession: makeSession)
        }
        func clean() {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        var isBlocked: Bool { model.library.model.playback.isRecording && model.naming.player.isRecording }
        func start(automatic: Bool = false) {
            model.startRecording(
                .init(
                    audio: .outputs([1]), appID: "架空", appName: "架空",
                    meeting: automatic ? DetectedMeeting(appID: "架空", pid: 1) : nil))
        }
    }

    /// `change` の間に、`read` で読んだ値の変更が画面へ知らされるか。
    private func notifies(_ read: () -> Void, during change: () -> Void) -> Bool {
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking(read) { changed.withLock { $0 = true } }
        change()
        return changed.withLock { $0 }
    }

    /// 画面は `AppModel` だけを見る。録音の値は別の型が持つので、その変更も届くことを確かめる。
    @Test func recordingStateReachesTheScreen() async throws {
        var recording: FakeRecording?
        var failed = false
        let rig = try Rig { new in
            if !failed {
                failed = true
                return .failure(.noProcess)
            }
            let made = FakeRecording(new)
            recording = made
            return .success(made)
        }
        defer { rig.clean() }
        let model = rig.model
        #expect(
            notifies {
                _ = model.problems
            } during: {
                rig.start()
            })
        #expect(model.problems.contains(.recordingNotStarted))
        #expect(
            notifies {
                _ = model.phase
            } during: {
                rig.start(automatic: true)
            })
        #expect(model.phase == .recording(app: "架空", confirmingEnd: false))
        #expect(model.canDecline)
        #expect(!model.problems.contains(.recordingNotStarted))
        try #require(recording).finishing.signal()
        await model.stopRecording()
        #expect(model.phase == .idle)
        #expect(!model.canDecline)
    }

    @Test(arguments: [true, false]) func soundsStopBeforeTheSessionIsMade(automatic: Bool) async throws {
        var blockedAtStart: Bool?
        var recording: FakeRecording?
        weak var app: AppModel?
        let rig = try Rig { new in
            blockedAtStart = app?.library.model.playback.isRecording
            let made = FakeRecording(new)
            recording = made
            return .success(made)
        }
        defer { rig.clean() }
        app = rig.model
        #expect(!rig.isBlocked)
        rig.start(automatic: automatic)
        #expect(blockedAtStart == true)
        #expect(rig.isBlocked)
        let made = try #require(recording)
        // 止める操作のあとも、仕上げが済むまでは鳴らさない。
        let stopping = Task { automatic ? await rig.model.declineRecording() : await rig.model.stopRecording() }
        try await waitUntil { !rig.model.phase.isRecording }
        #expect(rig.isBlocked)
        made.finishing.signal()
        await stopping.value
        #expect(!rig.model.library.model.playback.isRecording)
        #expect(!rig.model.naming.player.isRecording)
    }

    @Test func failedStartLiftsTheBlock() throws {
        let rig = try Rig { _ in .failure(.noProcess) }
        defer { rig.clean() }
        rig.start()
        #expect(!rig.model.phase.isRecording)
        #expect(!rig.model.library.model.playback.isRecording)
        #expect(!rig.model.naming.player.isRecording)
    }

    @Test func nextRecordingKeepsTheBlockWhileThePreviousFinishes() async throws {
        var recordings: [FakeRecording] = []
        let rig = try Rig { new in
            let made = FakeRecording(new)
            recordings.append(made)
            return .success(made)
        }
        defer { rig.clean() }
        rig.start()
        let first = Task { await rig.model.stopRecording() }
        try await waitUntil { !rig.model.phase.isRecording }
        rig.start()
        #expect(recordings.count == 2)
        recordings[0].finishing.signal()
        await first.value
        #expect(rig.isBlocked)
        recordings[1].finishing.signal()
        await rig.model.stopRecording()
        #expect(!rig.model.library.model.playback.isRecording)
    }

    /// 作りかけの会議と、処理の一覧を読めないときは、履歴から動かさない。
    @Test func protectsTheMeetingBeingRecorded() async throws {
        var recording: FakeRecording?
        let rig = try Rig { new in
            let made = FakeRecording(new)
            recording = made
            return .success(made)
        }
        defer { rig.clean() }
        #expect(await rig.model.library.model.currentProtection() == .pending([]))
        rig.start()
        let made = try #require(recording)
        #expect(await rig.model.library.model.currentProtection() == .pending([OutputNaming.shortID(made.new.id)]))
        made.finishing.signal()
        await rig.model.stopRecording()
        try FileManager.default.createDirectory(at: rig.folder, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: rig.folder.appendingPathComponent("jobs.json"))
        #expect(await rig.model.library.model.currentProtection() == .unknown)
    }

    /// 相手の音が一度も届かないまま終わったら、許可の案内を残す。届いた録音なら消す。
    @Test(arguments: [false, true]) func missingAudioNoticeStaysAfterASilentRecording(heard: Bool) async throws {
        var recording: FakeRecording?
        var denied = false
        let rig = try Rig { new in
            if !denied {
                denied = true
                return .failure(.permissionDenied)
            }
            let made = FakeRecording(new)
            made.hasMeetingAudio = heard
            recording = made
            return .success(made)
        }
        defer { rig.clean() }
        rig.start()
        #expect(rig.model.problems.contains(.meetingAudioMissing))
        rig.start()
        try #require(recording).finishing.signal()
        await rig.model.stopRecording()
        #expect(rig.model.problems.contains(.meetingAudioMissing) == !heard)
    }

    @Test func rebuildGiveUpIsShownUntilRecoveryAndStop() async throws {
        var recording: FakeRecording?
        let rig = try Rig { new in
            let made = FakeRecording(new)
            recording = made
            return .success(made)
        }
        defer { rig.clean() }
        rig.start()
        let made = try #require(recording)
        made.meetingAudioCaptureLost = true
        made.interruptedMeetingAudio = true
        try await waitUntil { rig.model.problems.contains(.meetingAudioRebuildFailed) }
        #expect(!rig.model.problems.contains(.microphoneRebuildFailed))
        made.microphoneCaptureLost = true
        made.interruptedMicrophone = true
        try await waitUntil { rig.model.problems.contains(.microphoneRebuildFailed) }
        made.meetingAudioCaptureLost = false
        made.microphoneCaptureLost = false
        try await waitUntil {
            !rig.model.problems.contains(.meetingAudioRebuildFailed)
                && !rig.model.problems.contains(.microphoneRebuildFailed)
        }
        made.meetingAudioCaptureLost = true
        try await waitUntil { rig.model.problems.contains(.meetingAudioRebuildFailed) }
        let stopping = Task { await rig.model.stopRecording() }
        try await waitUntil { !rig.model.phase.isRecording }
        made.finishing.signal()
        await stopping.value
        #expect(!rig.model.problems.contains(.meetingAudioRebuildFailed))
        #expect(!rig.model.problems.contains(.microphoneRebuildFailed))
        #expect(made.interruptedMeetingAudio)
    }

    /// 書けない間と、空きが少ない間だけ知らせる。録音が終われば消す。
    @Test func storageProblemsAreShownWhileRecording() async throws {
        var recording: FakeRecording?
        let recorder = MeetingRecorder(
            directory: FileManager.default.temporaryDirectory, notifier: RecordingNotifier()
        ) { new in
            let made = FakeRecording(new)
            recording = made
            return .success(made)
        }
        recorder.readFreeSpace = { _ in Tuning.recordingFreeSpace - 1 }
        recorder.startRecording(.init(audio: .outputs([1]), appID: "架空", appName: "架空", meeting: nil))
        let made = try #require(recording)
        try await waitUntil { recorder.problems == [.storageLow] }
        // 途中で増えた音のプロセスも、始めてすぐから見る。
        try await waitUntil { made.sourceChecks.withLock { $0 } > 0 }
        made.isFailingToSave = true
        recorder.checkCaptures()
        #expect(recorder.problems == [.storageLow, .recordingNotSaved])
        made.isFailingToSave = false
        recorder.checkCaptures()
        #expect(recorder.problems == [.storageLow])
        made.finishing.signal()
        await recorder.stopRecording()
        #expect(recorder.problems.isEmpty)
    }

    /// 3 秒ごとの見守りは、値が変わらなければ知らせを出さない（開いているメニューを作り直さないため）。
    @Test func unchangedCaptureChecksAreSilent() async throws {
        var recording: FakeRecording?
        let recorder = MeetingRecorder(
            directory: FileManager.default.temporaryDirectory, notifier: RecordingNotifier()
        ) { new in
            let made = FakeRecording(new)
            recording = made
            return .success(made)
        }
        recorder.startRecording(.init(audio: .outputs([1]), appID: "架空", appName: "架空", meeting: nil))
        let made = try #require(recording)
        func notifiesOnCheck() -> Bool {
            notifies {
                _ = recorder.problems
            } during: {
                recorder.checkCaptures()
            }
        }
        #expect(!notifiesOnCheck())
        made.meetingAudioCaptureLost = true
        #expect(notifiesOnCheck())
        #expect(recorder.problems == [.meetingAudioRebuildFailed])
        #expect(!notifiesOnCheck())
        made.meetingAudioCaptureLost = false
        #expect(notifiesOnCheck())
        #expect(recorder.problems.isEmpty)
        #expect(!notifiesOnCheck())
        made.finishing.signal()
        await recorder.stopRecording()
    }
}
