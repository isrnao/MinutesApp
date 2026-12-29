import MinutesAudio
import Testing

@testable import MinutesApp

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

    @Test func separatePlayersWithTheSameNameAreSelectableIndividually() {
        let candidates = SystemSnapshotProvider.candidates(from: [
            Source(pid: 30, appID: nil, name: "Player", availableBeforePlayback: false, input: false, output: true),
            Source(pid: 31, appID: nil, name: "Player", availableBeforePlayback: false, input: false, output: true),
        ])
        #expect(Set(candidates.map(\.appID)).count == 2)
        #expect(Set(candidates.map(\.name)).count == 2)
        #expect(candidates.map(\.target) == [.outputs([30]), .outputs([31])])
    }
}
