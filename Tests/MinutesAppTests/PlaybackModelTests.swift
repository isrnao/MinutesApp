import Foundation
import MinutesCore
import Testing

@testable import MinutesApp
@testable import MinutesPipeline

@MainActor
@Suite(.serialized) struct PlaybackModelTests {
    /// 部品を差し替えた再生と、その音源。
    @MainActor final class Rig {
        let engine = FakeEngine()
        let watches = FakeWatches()
        var engines = 0
        var outputChanged: (@MainActor () -> Void)?
        var away: (@MainActor () -> Void)?
        private(set) var model: PlaybackModel!

        init(
            gate: TestGate = TestGate(open: true), seconds: [MeetingFileKind: Double] = [:],
            failing: [MeetingFileKind: AudioProblem] = [:]
        ) {
            var environment = PlaybackModel.Environment()
            environment.makeEngine = { [unowned self] in
                self.engines += 1
                return self.engine
            }
            environment.duration = { file in
                await gate.wait()
                if let problem = failing[file.kind] { return .failure(problem) }
                return .success(seconds[file.kind] ?? 100)
            }
            environment.watchOutput = { [unowned self] change in
                self.outputChanged = change
                return self.watches.add()
            }
            environment.watchAway = { [unowned self] change in
                self.away = change
                return self.watches.add()
            }
            model = PlaybackModel(environment: environment)
        }

        func ready(_ meeting: SavedMeeting) async throws {
            model.load(meeting)
            try await waitUntil { self.model.duration != nil }
        }

        func playing(_ meeting: SavedMeeting) async throws {
            try await ready(meeting)
            model.play()
            engine.onEvent?(.playing)
        }
    }

    private let box: SampleFolder
    private let meeting: SavedMeeting
    init() throws {
        box = try SampleFolder()
        meeting = try box.meeting(try box.add("定例", delay: 2))
    }
    private func clean() { box.remove() }

    @Test func openingAMeetingIsSilentAndDoesNotTouchThePlayer() async throws {
        defer { clean() }
        let rig = Rig()
        #expect(rig.model.phase == .empty)
        rig.model.load(meeting)
        #expect(rig.model.phase == .preparing)
        #expect(!rig.model.canPlay)
        try await waitUntil { rig.model.phase == .ready }
        #expect(rig.model.track == .mix)
        #expect(rig.model.duration == 100)
        #expect(rig.engines == 0)
        #expect(rig.watches.active == 0)
    }

    @Test func playsPausesAndRestartsFromTheEnd() async throws {
        defer { clean() }
        let rig = Rig()
        var stoppedOthers = 0
        rig.model.willPlay = { stoppedOthers += 1 }
        try await rig.ready(meeting)
        rig.model.play()
        #expect(rig.model.phase == .preparing)
        #expect(rig.engine.isPlaying)
        #expect(stoppedOthers == 1)
        rig.engine.onEvent?(.playing)
        #expect(rig.model.phase == .playing)
        rig.engine.onEvent?(.time(12))
        #expect(rig.model.position == 12)
        rig.engine.currentTime = 12.4
        rig.model.pause()
        #expect(rig.model.phase == .paused)
        #expect(rig.model.position == 12.4)
        #expect(rig.watches.active == 0)
        rig.model.play()
        rig.engine.onEvent?(.playing)
        rig.engine.onEvent?(.ended)
        #expect(rig.model.phase == .ended)
        #expect(rig.model.position == 100)
        #expect(!rig.model.wantsPlay)
        #expect(rig.watches.active == 0)
        // 末尾からは先頭に戻る。移り終わるまで音を出さない。
        let plays = rig.engine.plays
        rig.model.play()
        #expect(rig.engine.seeks.last == 0)
        #expect(rig.engine.plays == plays)
        rig.engine.finishSeek()
        #expect(rig.engine.plays == plays + 1)
        rig.model.unload()
    }

    @Test func skipsAccumulateAndStopAtTheEdges() async throws {
        defer { clean() }
        let rig = Rig()
        try await rig.playing(meeting)
        rig.engine.onEvent?(.time(30))
        for _ in 0..<3 { rig.model.skip(10) }
        #expect(rig.model.position == 60)
        #expect(rig.engine.seeks == [40, 50, 60])
        // 移る途中に届く前の位置は使わない。
        rig.engine.onEvent?(.time(31))
        #expect(rig.model.position == 60)
        let plays = rig.engine.plays
        rig.engine.finishSeek(false)
        rig.engine.finishSeek(false)
        #expect(rig.engine.plays == plays)
        rig.engine.finishSeek()
        #expect(rig.engine.plays == plays + 1)
        rig.model.skip(-1_000)
        #expect(rig.model.position == 0)
        rig.model.skip(1_000)
        #expect(rig.model.position == 100)
        #expect(rig.model.phase == .ended)
        rig.model.skip(-10)
        #expect(rig.model.position == 90)
        #expect(rig.model.phase == .paused)
        rig.model.unload()
    }

    @Test func sliderValueFollowsTheKnobCenter() {
        func value(_ x: CGFloat, width: CGFloat = 220) -> Double {
            PositionSliderView.value(atKnobCenter: x, knobWidth: 20, width: width, maximum: 100)
        }
        #expect(value(10) == 0)
        #expect(value(110) == 50)
        #expect(value(210) == 100)
        // 端より外と、つまみより狭いとき。
        #expect(value(-500) == 0)
        #expect(value(900) == 100)
        #expect(value(15, width: 20) == 0)
    }

    @Test func scrubbingPausesThenSeeksOnce() async throws {
        defer { clean() }
        let rig = Rig()
        try await rig.playing(meeting)
        rig.model.beginScrub()
        #expect(!rig.engine.isPlaying)
        for target in stride(from: 10.0, through: 50, by: 10) { rig.model.scrub(to: target) }
        #expect(rig.model.displayedPosition == 50)
        #expect(rig.engine.seeks.isEmpty)
        rig.model.endScrub()
        #expect(rig.engine.seeks == [50])
        #expect(!rig.engine.isPlaying)
        rig.engine.finishSeek()
        #expect(rig.engine.isPlaying)
        // 止まっているときに動かしても、鳴らさない。
        rig.model.pause()
        let plays = rig.engine.plays
        rig.model.beginScrub()
        rig.model.scrub(to: 20)
        rig.model.endScrub()
        rig.engine.finishSeek()
        #expect(rig.engine.plays == plays)
        #expect(rig.model.position == 20)
        rig.model.unload()
    }

    @Test func rateChangesNeverStartPlayback() async throws {
        defer { clean() }
        let rig = Rig()
        try await rig.ready(meeting)
        rig.model.setRate(1.5)
        #expect(rig.engines == 0)
        rig.model.play()
        #expect(rig.engine.rate == 1.5)
        rig.model.pause()
        rig.model.setRate(2)
        #expect(!rig.engine.isPlaying)
        rig.model.setRate(7)
        #expect(rig.model.rate == 2)
        // 会議を替えても同じ速さ。閉じたら元に戻す。
        rig.model.load(meeting)
        #expect(rig.model.rate == 2)
        rig.model.close()
        #expect(rig.model.rate == 1)
    }

    // MARK: 録音との競合

    @Test func recordingStopsEverythingAndDoesNotResume() async throws {
        defer { clean() }
        let rig = Rig()
        // 再生中。
        try await rig.playing(meeting)
        rig.model.setRecording(true)
        #expect(!rig.engine.isPlaying)
        #expect(rig.model.phase == .paused)
        rig.model.play()
        rig.model.togglePlay()
        #expect(!rig.engine.isPlaying)
        // 止めた後に、遅れて届いた知らせ。
        rig.engine.onEvent?(.playing)
        #expect(rig.model.phase == .paused)
        #expect(!rig.engine.isPlaying)
        rig.model.setRecording(false)
        #expect(!rig.engine.isPlaying)
        #expect(rig.model.canPlay)
        // 移動の途中。
        rig.model.play()
        rig.model.seek(to: 40)
        rig.model.setRecording(true)
        rig.engine.finishSeek()
        #expect(!rig.engine.isPlaying)
        rig.model.setRecording(false)
        #expect(rig.model.position == 40)
        // スライダーを動かしている途中。
        rig.model.play()
        rig.model.beginScrub()
        rig.model.setRecording(true)
        rig.model.scrub(to: 70)
        rig.model.endScrub()
        while rig.engine.pendingSeeks > 0 { rig.engine.finishSeek() }
        #expect(!rig.engine.isPlaying)
        #expect(rig.model.position == 70)
        rig.model.setRecording(false)
        #expect(!rig.engine.isPlaying)
        #expect(rig.watches.active == 0)
    }

    @Test func recordingDuringPreparationDoesNotWaitForIt() async throws {
        defer { clean() }
        let gate = TestGate()
        let rig = Rig(gate: gate)
        rig.model.load(meeting)
        rig.model.setRecording(true)
        await gate.open()
        try await waitUntil { rig.model.duration != nil }
        #expect(!rig.model.canPlay)
        rig.model.play()
        #expect(rig.engines == 0)
    }

    @Test func deviceChangeAndSleepPauseWithoutResuming() async throws {
        defer { clean() }
        let rig = Rig()
        try await rig.playing(meeting)
        rig.outputChanged?()
        #expect(rig.model.phase == .paused)
        #expect(rig.model.notice == "出力先が変わったため一時停止しました")
        rig.model.play()
        #expect(rig.model.notice == nil)
        rig.away?()
        #expect(!rig.engine.isPlaying)
        #expect(rig.watches.active == 0)
    }

    // MARK: 音源と時刻

    @Test func switchingTracksKeepsTheMeetingTime() async throws {
        defer { clean() }
        let rig = Rig()
        try await rig.playing(meeting)
        rig.model.jump(toMeetingTime: 50)
        #expect(rig.model.position == 50)
        rig.model.select(.mic, in: meeting)
        #expect(!rig.engine.isPlaying)
        try await waitUntil { rig.model.duration != nil }
        #expect(rig.model.track == .mic)
        #expect(rig.model.position == 48)
        #expect(!rig.model.wantsPlay)
        rig.model.jump(toMeetingTime: 1)
        #expect(rig.model.position == 0)
        #expect(rig.model.notice == "この音源は、その時刻より後に始まっています")
        // マイクの先頭は、会議の 2 秒目。
        rig.model.select(.app, in: meeting)
        try await waitUntil { rig.model.duration != nil }
        #expect(rig.model.position == 2)
    }

    @Test func switchingToAShorterTrackStopsAtItsEnd() async throws {
        defer { clean() }
        let rig = Rig(seconds: [.micAudio: 10])
        try await rig.ready(meeting)
        rig.model.seek(to: 60)
        rig.model.select(.mic, in: meeting)
        try await waitUntil { rig.model.duration != nil }
        #expect(rig.model.position == 10)
        #expect(rig.model.notice == "この音源は、その時刻より前に終わっています")
    }

    @Test func jumpWhilePlayingContinuesAndWhilePausedOnlyMoves() async throws {
        defer { clean() }
        let rig = Rig()
        try await rig.ready(meeting)
        #expect(rig.model.canJump)
        rig.model.jump(toMeetingTime: 30)
        #expect(rig.model.position == 30)
        #expect(rig.engines == 0)
        rig.model.play()
        #expect(rig.engine.seeks == [30])
        rig.engine.finishSeek()
        rig.engine.onEvent?(.playing)
        rig.model.jump(toMeetingTime: 45)
        rig.engine.finishSeek()
        #expect(rig.engine.isPlaying)
        // 録音より後の時刻。
        rig.model.jump(toMeetingTime: 500)
        #expect(rig.model.position == 100)
        #expect(!rig.engine.isPlaying)
        #expect(rig.model.notice != nil)
        rig.model.unload()
    }

    @Test func unknownDelayDisablesJumpButNotPlayback() async throws {
        defer { clean() }
        let name = try box.add("説明なし", kinds: [.minutes, .appAudio, .mixAudio])
        let bare = try box.meeting(name)
        let rig = Rig()
        try await rig.ready(bare)
        #expect(rig.model.canPlay)
        #expect(!rig.model.canJump)
        rig.model.seek(to: 20)
        rig.model.select(.app, in: bare)
        try await waitUntil { rig.model.duration != nil }
        #expect(rig.model.position == 0)
        #expect(rig.model.notice != nil)
        #expect(rig.model.canJump)
    }

    @Test func neverChoosesTheMicrophoneByItself() async throws {
        defer { clean() }
        let only = try box.meeting(try box.add("マイクだけ", kinds: [.minutes, .micAudio]))
        let rig = Rig()
        rig.model.load(only)
        #expect(rig.model.track == nil)
        #expect(rig.model.phase == .empty)
        #expect(!rig.model.canPlay)
        rig.model.select(.mic, in: only)
        try await waitUntil { rig.model.phase == .ready }
    }

    @Test func brokenTrackExplainsAndOthersStillPlay() async throws {
        defer { clean() }
        let rig = Rig(failing: [.mixAudio: .empty])
        rig.model.load(meeting)
        try await waitUntil { rig.model.phase == .failed(.empty) }
        #expect(rig.model.track == .mix)
        #expect(rig.model.problem(of: .mix) == .empty)
        #expect(rig.model.problem(of: .app) == nil)
        // 同じ音源を選び直すと、もう一度調べる。
        rig.model.select(.mix, in: meeting)
        #expect(rig.model.phase == .preparing)
        try await waitUntil { rig.model.phase == .failed(.empty) }
        rig.model.select(.app, in: meeting)
        try await waitUntil { rig.model.canPlay }
        // 再生の途中で読めなくなった。
        rig.model.play()
        rig.engine.onEvent?(.failed)
        #expect(rig.model.phase == .failed(.unreadable))
        #expect(rig.engine.url == nil)
        #expect(rig.watches.active == 0)
    }

    // MARK: ファイルの変化

    @Test func rereadingTheSameFilesKeepsPlaying() async throws {
        defer { clean() }
        let rig = Rig()
        try await rig.playing(meeting)
        rig.model.update(try box.meeting(meeting.name.text))
        #expect(rig.engine.isPlaying)
        #expect(rig.engine.loads == 1)
        // 別の種類が消えても、鳴らしている音源は続ける。
        try FileManager.default.removeItem(at: box.url(.micAudio, meeting.name.text))
        rig.model.update(try box.meeting(meeting.name.text))
        #expect(rig.engine.isPlaying)
        #expect(rig.model.files[.mic] == nil)
        // 差し替えられたら止める。
        try Data(count: 50).write(to: box.url(.mixAudio, meeting.name.text))
        rig.model.update(try box.meeting(meeting.name.text))
        #expect(!rig.engine.isPlaying)
        #expect(rig.engine.url == nil)
        #expect(rig.model.notice != nil)
        try await waitUntil { rig.model.duration != nil }
        try FileManager.default.removeItem(at: box.url(.mixAudio, meeting.name.text))
        rig.model.update(try box.meeting(meeting.name.text))
        #expect(rig.model.phase == .empty)
        #expect(rig.model.track == nil)
    }

    @Test func renamedFileIsReopenedFromTheNewPlace() async throws {
        defer { clean() }
        let rig = Rig()
        try await rig.playing(meeting)
        rig.engine.currentTime = 25
        rig.model.pause()
        let new = OutputNaming.basename(title: "新しい名前", start: SampleFolder.start, id: UUID())
        try FileManager.default.moveItem(at: box.url(.mixAudio, meeting.name.text), to: box.url(.mixAudio, new))
        rig.model.update(try box.meeting(new))
        rig.model.play()
        #expect(rig.engine.url == box.url(.mixAudio, new))
        #expect(rig.engine.seeks.last == 25)
        rig.model.unload()
    }

    @Test func releasedFileResumesFromTheSamePlace() async throws {
        defer { clean() }
        let rig = Rig()
        try await rig.playing(meeting)
        rig.engine.currentTime = 33
        rig.model.release()
        #expect(rig.engine.url == nil)
        #expect(rig.watches.active == 0)
        // 前のファイルの、遅れて届いた知らせ。
        rig.engine.onEvent?(.time(80))
        #expect(rig.model.position == 33)
        rig.model.update(try box.meeting(meeting.name.text))
        rig.model.play()
        #expect(rig.engine.seeks == [33])
        rig.model.unload()
        // 準備の途中で手放しても、読み直せば続きを調べる。
        let gate = TestGate()
        let slow = Rig(gate: gate)
        slow.model.load(meeting)
        slow.model.release()
        slow.model.update(meeting)
        await gate.open()
        try await waitUntil { slow.model.phase == .ready }
    }

    @Test func oldPreparationNeverReplacesTheCurrentMeeting() async throws {
        defer { clean() }
        let other = try box.meeting(try box.add("別の会", kinds: [.minutes]))
        let gate = TestGate()
        let rig = Rig(gate: gate)
        rig.model.load(meeting)
        rig.model.load(other)
        await gate.open()
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.model.phase == .empty)
        #expect(rig.model.duration == nil)
    }

    @Test func hundredMeetingsLeaveNothingBehind() async throws {
        defer { clean() }
        let rig = Rig()
        for _ in 0..<100 {
            try await rig.playing(meeting)
            rig.engine.onEvent?(.time(5))
        }
        rig.model.close()
        #expect(rig.watches.active == 0)
        #expect(rig.engine.url == nil)
        #expect(rig.engines == 1)
        #expect(rig.model.files.isEmpty)
    }
}
