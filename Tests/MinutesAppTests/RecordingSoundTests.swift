import Foundation
import MinutesAudio
import MinutesCore
import MinutesPipeline
import Testing

@testable import MinutesApp
@testable import MinutesRuntime

/// 会議の録音と、再生・試聴の音を重ねない。
@MainActor
@Suite(.serialized) struct RecordingSoundTests {
    /// 仕上げを待たせられる録音。
    private final class FakeRecording: RecordingControl {
        let new: (id: UUID, directory: URL, name: String, start: Date)
        let finishing = DispatchSemaphore(value: 0)
        init(_ new: AppModel.NewRecording) { self.new = (new.id, new.directory, new.name, new.startedAt) }
        var hasMeetingAudio: Bool { true }
        func restartCaptures() {}
        func discard() { finishing.wait() }
        func finish(at date: Date) -> FinishedRecording {
            finishing.wait()
            let files = RecordingFiles(directory: new.directory, name: new.name)
            return FinishedRecording(
                id: new.id, files: files,
                metadata: RecordingMetadata(
                    title: "会議", appName: "架空", startedAt: new.start, stoppedAt: date, micDelaySeconds: 0,
                    files: files), warnings: [])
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
}
