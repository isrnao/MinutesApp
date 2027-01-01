import Foundation
import Testing

@testable import Gijineko
@testable import MinutesAudio

@Suite struct ManualRecordingTests {
    typealias Source = SystemSnapshotProvider.AudioSource

    @Test func playbackDoesNotRequireAMicrophoneOrRegularWindow() {
        let candidates = SystemSnapshotProvider.candidates(from: [
            Source(pid: 10, appID: "call", name: "A", availableBeforePlayback: true, input: true, output: false),
            Source(pid: 11, appID: "player", name: "B", availableBeforePlayback: false, input: false, output: true),
            Source(pid: 12, appID: "idle", name: "C", availableBeforePlayback: true, input: false, output: false),
            Source(pid: 13, appID: nil, name: "D", availableBeforePlayback: false, input: false, output: false),
        ])
        #expect(candidates.map(\.name) == ["B", "A", "C"])
        #expect(candidates.map(\.isPlaying) == [true, false, false])
        #expect(candidates.map(\.target) == [.outputs([11]), .application(10), .application(12)])
    }

    @Test func browserCapturesOnlyItsOutputProcesses() throws {
        let sources = [20, 23, 21, 21].map {
            Source(
                pid: $0, appID: "browser", name: "Browser", availableBeforePlayback: true,
                input: $0 == 20, output: $0 != 20)
        }
        let candidates = SystemSnapshotProvider.candidates(from: sources)
        #expect(candidates.count == 1)
        let browser = try #require(candidates.first)
        #expect(browser.target.pids == [21, 23])
    }

    private let audioService = ["--type=utility", "--utility-sub-type=audio.mojom.AudioService"]

    /// 渡したプロセスのうち、タップするもの。引数を読めないプロセスは `unreadable` に入れる。
    private func tapped(_ arguments: [pid_t: [String]], unreadable: [pid_t] = [], playing: Set<pid_t>) -> [pid_t] {
        ProcessSelection.audioRelevant(
            (arguments.keys + unreadable).sorted(), arguments: { arguments[$0] }, isPlaying: playing.contains)
    }

    @Test func outputTargetsKeepEveryProcessWhenNoAudioServiceIsPresent() {
        #expect(
            tapped([21: ["--type=renderer"], 23: ["--type=gpu-process"], 24: ["App"]], playing: []) == [21, 23, 24])
    }

    @Test func unreadableArgumentsAreNotTreatedAsChromiumChildren() {
        #expect(tapped([1: audioService, 3: ["--type=renderer"]], unreadable: [2], playing: []) == [1, 2])
    }

    /// 音声サービスがあっても、別の子から相手の声を出すアプリがある。カメラの子は、音を出していても外す。
    @Test func playingChildrenRemainAfterChromiumFiltering() {
        let camera = ["--type=utility", "--utility-sub-type=video_capture.mojom.VideoCaptureService"]
        let app: [pid_t: [String]] = [
            10: ["App"], 11: audioService, 12: audioService, 13: ["--type=renderer"], 14: ["--type=renderer"],
            15: camera,
        ]
        #expect(tapped(app, playing: [13, 15]) == [10, 11, 12, 13])
        #expect(tapped(app, playing: []) == [10, 11, 12])
        #expect(ProcessSelection.Target.outputs([21, 23]).pids == [21, 23])
    }

    @Test func separatePlayersWithTheSameNameAreSelectableIndividually() {
        let candidates = SystemSnapshotProvider.candidates(from: [
            Source(pid: 30, appID: nil, name: "Player", availableBeforePlayback: false, input: false, output: true),
            Source(pid: 31, appID: nil, name: "Player", availableBeforePlayback: false, input: false, output: true),
        ])
        #expect(Set(candidates.map(\.appID)).count == 2)
        #expect(Set(candidates.map(\.name)).count == 2)
        #expect(candidates.map(\.target) == [.outputs([30]), .outputs([31])])
    }

    /// メニューを続けて開いたとき、先に始めて遅れた一覧で、新しい一覧を上書きしない。
    @MainActor @Test func lateCandidatesNeverReplaceNewerOnes() async throws {
        func candidate(_ name: String) -> SystemSnapshotProvider.Candidate {
            .init(appID: name, name: name, target: .outputs([1]))
        }
        let (old, new) = (candidate("前"), candidate("今"))
        let recorder = MeetingRecorder(
            directory: FileManager.default.temporaryDirectory, notifier: RecordingNotifier()
        ) { _ in .failure(.noProcess) }
        let gate = TestGate()
        let late = LibraryModelTests.Counter()
        recorder.readCandidates = {
            await gate.wait()
            late.add()
            return [old]
        }
        recorder.refreshCandidates()
        recorder.readCandidates = { [new] }
        recorder.refreshCandidates()
        try await waitUntil { recorder.candidates == [new] }
        await gate.open()
        try await waitUntil { late.value == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.candidates == [new])
    }
}
