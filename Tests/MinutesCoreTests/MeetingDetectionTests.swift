import Testing

@testable import MinutesCore

@Suite struct MeetingDetectionTests {
    private let teamsCall = SystemSnapshot.Assertion(
        pid: 101, processName: "MSTeams", name: "Call in progress", type: "PreventUserIdleDisplaySleep")
    private let start = ContinuousClock.now

    /// 3 秒ごとに `snapshots` を順に見せ、それぞれの結果を返す。
    private func poll(
        _ detector: inout MeetingDetector, _ snapshots: [SystemSnapshot], from second: Int = 0
    ) -> [DetectedMeeting?] {
        var results: [DetectedMeeting?] = []
        for (index, snapshot) in snapshots.enumerated() {
            results.append(detector.check(snapshot, at: start + .seconds(second + index * 3)))
        }
        return results
    }

    @Test func teamsNeedsTwoConsecutivePolls() {
        var detector = MeetingDetector(watched: [.teams, .zoom, .slack])
        let snapshot = SystemSnapshot(
            assertions: [teamsCall],
            windows: [
                .init(ownerName: "Microsoft Teams", title: "Chat | Microsoft Teams", width: 800, height: 600),
                .init(ownerName: "Microsoft Teams", title: "週次定例 | Microsoft Teams", width: 800, height: 600),
            ])
        let results = poll(&detector, [snapshot, snapshot])
        #expect(results[0] == nil)
        #expect(results[1] == DetectedMeeting(app: .teams, title: "週次定例", pid: 101))
    }

    @Test func missedPollResetsTheCount() {
        var detector = MeetingDetector(watched: [.teams])
        let call = SystemSnapshot(assertions: [teamsCall])
        let results = poll(&detector, [call, SystemSnapshot(), call, call])
        #expect(results.map { $0?.app } == [nil, nil, nil, .teams])
    }

    @Test func ignoresUnwatchedAppsAndOtherAssertions() {
        var detector = MeetingDetector(watched: [.zoom])
        let idleTeams = SystemSnapshot.Assertion(pid: 1, processName: "MSTeams", name: "Playing audio", type: "x")
        let snapshot = SystemSnapshot(assertions: [teamsCall, idleTeams])
        #expect(poll(&detector, [snapshot, snapshot, snapshot]).allSatisfy { $0 == nil })
    }

    @Test func zoomMatchesByAssertionTypeAndSlackByMicInput() {
        let zoom = SystemSnapshot.Assertion(
            pid: 7, processName: "zoom.us", name: "Describe Activity Type", type: "NoDisplaySleepAssertion")
        #expect(MeetingDetector.activePID(.zoom, in: SystemSnapshot(assertions: [zoom])) == 7)
        let huddle = SystemSnapshot.AudioProcess(
            bundleID: "com.tinyspeck.slackmacgap.helper", pid: 9, isRunningInput: true, isRunningOutput: true)
        #expect(MeetingDetector.activePID(.slack, in: SystemSnapshot(audioProcesses: [huddle])) == 9)
        // 音を出しているだけ（通知音や動画の再生）では、会議とみなさない。
        let idle = SystemSnapshot.AudioProcess(
            bundleID: "com.tinyspeck.slackmacgap", pid: 9, isRunningInput: false, isRunningOutput: true)
        #expect(MeetingDetector.activePID(.slack, in: SystemSnapshot(audioProcesses: [idle])) == nil)
    }

    @Test func titleFallsBackToPlaceholder() {
        #expect(MeetingDetector.title(for: .slack, windows: []) == "Slack Call")
        let home = SystemSnapshot.Window(ownerName: "zoom.us", title: "Home", width: 1, height: 1)
        #expect(MeetingDetector.title(for: .zoom, windows: [home]) == "Zoom Call")
        let call = SystemSnapshot.Window(ownerName: "zoom.us", title: "1on1 - Zoom", width: 1, height: 1)
        #expect(MeetingDetector.title(for: .zoom, windows: [call]) == "1on1")
    }

    @Test func manualStopWaitsForEndAndAllowsOtherApps() {
        var detector = MeetingDetector(watched: [.teams, .zoom])
        let call = teams(call: true, input: true)
        #expect(poll(&detector, [call, call])[1]?.app == .teams)
        detector.suppressUntilEnd(.teams)
        let ongoing = poll(&detector, Array(repeating: call, count: 10), from: 6)
        #expect(ongoing.allSatisfy { $0 == nil })
        var both = call
        both.assertions.append(.init(pid: 7, processName: "zoom.us", name: "Zoom", type: "x"))
        #expect(poll(&detector, [both, both], from: 36)[1]?.app == .zoom)
        let quiet = teams(call: false)
        let resumed = poll(&detector, [quiet, call, call, quiet, quiet, quiet, call, call], from: 42)
        #expect(resumed.map { $0?.app } == [nil, nil, nil, nil, nil, nil, nil, .teams])
    }

    @Test func cooldownAfterHandledMeeting() {
        var detector = MeetingDetector(watched: [.teams])
        detector.reset(handled: .teams, at: start)
        let call = SystemSnapshot(assertions: [teamsCall])
        // 1・4 秒は待ち時間（5 秒）の中なので数えない。7・10 秒で 2 回続く。
        let results = poll(&detector, [call, call, call, call], from: 1)
        #expect(results.map { $0?.app } == [nil, nil, nil, .teams])
    }

    // MARK: 会議の終わり

    private let teamsMeeting = DetectedMeeting(app: .teams, title: "週次定例", pid: 101)

    /// Teams の通話の様子。録音中は、このアプリ自身も音の一覧に載る。
    private func teams(call: Bool, input: Bool = false, output: Bool = false) -> SystemSnapshot {
        SystemSnapshot(
            assertions: call ? [teamsCall] : [],
            audioProcesses: [
                .init(
                    bundleID: "com.microsoft.teams2.helper", pid: 102, isRunningInput: input, isRunningOutput: output),
                .init(bundleID: "local.llm-minutes.app", pid: 1, isRunningInput: true, isRunningOutput: false),
            ])
    }

    /// 秒と様子の組を順に見せ、それぞれの判定を返す。
    private func decide(
        _ meeting: DetectedMeeting, _ steps: [(second: Int, snapshot: SystemSnapshot)]
    ) -> [MeetingEndPolicy.Decision] {
        var policy = MeetingEndPolicy()
        var decisions: [MeetingEndPolicy.Decision] = []
        for step in steps {
            decisions.append(policy.check(meeting, in: step.snapshot, at: start + .seconds(step.second)))
        }
        return decisions
    }

    @Test func endsAfterFiveSecondsWhenAudioAlsoStopped() {
        let silent = teams(call: false)
        let decisions = decide(
            teamsMeeting, [(0, teams(call: true, input: true, output: true)), (3, silent), (7, silent), (8, silent)])
        #expect(decisions == [.ongoing, .confirming, .confirming, .ended(.audioStopped)])
    }

    @Test(arguments: [(true, false), (false, true)])
    func waitsFifteenSecondsWhileEitherSideOfAudioRuns(input: Bool, output: Bool) {
        let noisy = teams(call: false, input: input, output: output)
        let decisions = decide(
            teamsMeeting, [(0, teams(call: true, input: true, output: true)), (3, noisy), (17, noisy), (18, noisy)])
        #expect(decisions == [.ongoing, .confirming, .confirming, .ended(.signalLost)])
    }

    @Test func quietTimeCountsFromWhenAudioStops() {
        let call = teams(call: true, input: true, output: true)
        let noisy = teams(call: false, output: true)
        let silent = teams(call: false)
        // 手がかりは 3 秒、音は 6 秒に消える。7 秒に音が戻るので数え直し、8 秒から 5 秒たった 13 秒で止める。
        let decisions = decide(
            teamsMeeting,
            [(0, call), (3, noisy), (6, silent), (7, noisy), (8, silent), (12, silent), (13, silent)])
        #expect(
            decisions == [
                .ongoing, .confirming, .confirming, .confirming, .confirming, .confirming, .ended(.audioStopped),
            ])
    }

    @Test func returningMeetingRestartsBothWaits() {
        let call = teams(call: true, input: true, output: true)
        let silent = teams(call: false)
        let decisions = decide(
            teamsMeeting, [(0, call), (3, silent), (7, silent), (8, call), (11, silent), (15, silent), (16, silent)])
        #expect(
            decisions == [
                .ongoing, .confirming, .confirming, .ongoing, .confirming, .confirming, .ended(.audioStopped),
            ])
    }

    /// 音を一度も見ていないアプリと、一覧を読めないときは、止まったとは言えないので 15 秒待つ。
    @Test func unseenOrUnreadableAudioKeepsTheLongWait() {
        let neverSeen = decide(
            teamsMeeting,
            [(0, teams(call: true)), (3, teams(call: false)), (17, teams(call: false)), (18, teams(call: false))])
        #expect(neverSeen == [.ongoing, .confirming, .confirming, .ended(.signalLost)])
        let unreadable = decide(
            teamsMeeting,
            [
                (0, teams(call: true, input: true, output: true)), (3, SystemSnapshot()), (17, SystemSnapshot()),
                (18, SystemSnapshot()),
            ])
        #expect(unreadable == [.ongoing, .confirming, .confirming, .ended(.signalLost)])
    }

    /// Slack はマイクの使用が手がかりなので、マイクだけ止まって相手の音が流れている間は 15 秒待つ。
    @Test func slackWaitsWhileTheOtherSideIsPlaying() {
        func huddle(input: Bool, output: Bool) -> SystemSnapshot {
            SystemSnapshot(audioProcesses: [
                .init(
                    bundleID: "com.tinyspeck.slackmacgap.helper", pid: 9, isRunningInput: input,
                    isRunningOutput: output),
                .init(bundleID: "local.llm-minutes.app", pid: 1, isRunningInput: true, isRunningOutput: false),
            ])
        }
        let meeting = DetectedMeeting(app: .slack, title: "Slack Call", pid: 9)
        let micOff = decide(
            meeting,
            [
                (0, huddle(input: true, output: true)), (3, huddle(input: false, output: true)),
                (10, huddle(input: false, output: true)), (12, huddle(input: true, output: true)),
            ])
        #expect(micOff == [.ongoing, .confirming, .confirming, .ongoing])
        let left = decide(
            meeting,
            [
                (0, huddle(input: true, output: true)), (3, huddle(input: false, output: false)),
                (8, huddle(input: false, output: false)),
            ])
        #expect(left == [.ongoing, .confirming, .ended(.audioStopped)])
    }

    @Test func audioOfEveryMeetingAppIsRecognizedByBundle() {
        func state(_ app: MeetingApp, _ bundleID: String) -> MeetingDetector.AudioState {
            let process = SystemSnapshot.AudioProcess(
                bundleID: bundleID, pid: 5, isRunningInput: false, isRunningOutput: true)
            return MeetingDetector.audioState(of: app, in: SystemSnapshot(audioProcesses: [process]))
        }
        #expect(state(.teams, "com.microsoft.teams2") == .running)
        #expect(state(.zoom, "us.zoom.xos") == .running)
        #expect(state(.zoom, "us.zoom.ZoomMeeting") == .running)
        #expect(state(.slack, "com.tinyspeck.slackmacgap.helper") == .running)
        #expect(state(.zoom, "com.apple.Music") == .stopped)
        #expect(state(.zoom, "us.zoomer.app") == .stopped)
    }
}
