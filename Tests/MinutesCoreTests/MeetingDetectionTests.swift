import Testing

@testable import MinutesCore

@Suite struct MeetingDetectionTests {
    private let start = ContinuousClock.now
    private let browser = "example.browser"
    private let meetingApp = "example.meeting"
    private let callInProgress = "Call in progress"
    private let webCall = "WebRTC has active PeerConnections"

    /// 1 つのアプリの様子。`sign` は電源の要求の名前。
    private func state(
        _ appID: String, input: Bool = false, output: Bool = false, sign: String? = nil
    ) -> SystemSnapshot {
        SystemSnapshot(
            assertions: sign.map { [.init(appID: appID, name: $0)] } ?? [],
            audioProcesses: input || output
                ? [.init(appID: appID, pid: 9, isRunningInput: input, isRunningOutput: output)] : [])
    }

    private func both(_ left: SystemSnapshot, _ right: SystemSnapshot) -> SystemSnapshot {
        SystemSnapshot(
            assertions: left.assertions + right.assertions,
            audioProcesses: (left.audioProcesses ?? []) + (right.audioProcesses ?? []))
    }

    /// 3 秒ごとに `snapshots` を順に見せ、見つけたアプリを返す。
    private func poll(
        _ detector: inout MeetingDetector, _ snapshots: [SystemSnapshot], from second: Int = 0
    ) -> [String?] {
        var results: [String?] = []
        for (index, snapshot) in snapshots.enumerated() {
            results.append(detector.check(snapshot, at: start + .seconds(second + index * 3))?.appID)
        }
        return results
    }

    // MARK: 会議の始まり

    @Test func anyAppUsingMicrophoneAndOutputTwiceInARowIsAMeeting() {
        for appID in [browser, meetingApp] {
            var detector = MeetingDetector()
            let call = state(appID, input: true, output: true)
            #expect(poll(&detector, [call, SystemSnapshot(), call, call]) == [nil, nil, nil, appID])
        }
    }

    /// 入力と出力を別々の補助プロセスが扱うアプリも、1 つの会議とみなす。録音の起点は音を出しているほう。
    @Test func helpersOfOneAppAreCombined() {
        var detector = MeetingDetector()
        let snapshot = SystemSnapshot(audioProcesses: [
            .init(appID: browser, pid: 1, isRunningInput: true, isRunningOutput: false),
            .init(appID: browser, pid: 2, isRunningInput: false, isRunningOutput: true),
        ])
        #expect(detector.check(snapshot, at: start) == nil)
        #expect(detector.check(snapshot, at: start + .seconds(3)) == DetectedMeeting(appID: browser, pid: 2))
    }

    /// 動画の再生、音声入力、音楽を流しながらの音声入力、通話の接続だけを使うページ、着信中は、会議ではない。
    @Test func otherUsesOfAudioAreNotMeetings() {
        let others = [
            state(browser, output: true), state(browser, input: true),
            both(state("example.music", output: true), state("example.dictation", input: true)),
            state(browser, output: true, sign: webCall), state(meetingApp, sign: callInProgress),
            state(meetingApp, output: true, sign: "Playing audio"), SystemSnapshot(audioProcesses: nil),
        ]
        for other in others {
            var detector = MeetingDetector()
            #expect(poll(&detector, [other, other, other]) == [nil, nil, nil])
        }
    }

    @Test func mutedCallIsFoundWhenTheAppDeclaresIt() {
        var detector = MeetingDetector()
        let muted = state(meetingApp, output: true, sign: callInProgress)
        #expect(poll(&detector, [muted, muted]) == [nil, meetingApp])
    }

    @Test func manualStopWaitsForEndAndAllowsOtherApps() {
        var detector = MeetingDetector()
        let call = state(meetingApp, input: true, output: true)
        #expect(poll(&detector, [call, call]) == [nil, meetingApp])
        detector.suppressUntilEnd(meetingApp)
        #expect(poll(&detector, Array(repeating: call, count: 10), from: 6).allSatisfy { $0 == nil })
        let two = both(call, state(browser, input: true, output: true))
        #expect(poll(&detector, [two, two], from: 36) == [nil, browser])
        let quiet = SystemSnapshot()
        let resumed = poll(&detector, [quiet, call, call, quiet, quiet, quiet, call, call], from: 42)
        #expect(resumed == [nil, nil, nil, nil, nil, nil, nil, meetingApp])
    }

    @Test func cooldownAfterHandledMeeting() {
        var detector = MeetingDetector()
        detector.reset(handled: meetingApp, at: start)
        let call = state(meetingApp, input: true, output: true)
        // 1・4 秒は待ち時間（5 秒）の中なので数えない。7・10 秒で 2 回続く。
        #expect(poll(&detector, [call, call, call, call], from: 1) == [nil, nil, nil, meetingApp])
    }

    // MARK: 会議の終わり

    /// 秒と様子の組を順に見せ、それぞれの判定を返す。
    private func decide(
        _ appID: String, _ steps: [(second: Int, snapshot: SystemSnapshot)]
    ) -> [MeetingEndPolicy.Decision] {
        var policy = MeetingEndPolicy()
        let meeting = DetectedMeeting(appID: appID, pid: 9)
        var decisions: [MeetingEndPolicy.Decision] = []
        for step in steps {
            decisions.append(policy.check(meeting, in: step.snapshot, at: start + .seconds(step.second)))
        }
        return decisions
    }

    @Test func endsFiveSecondsAfterAllAudioStops() {
        let call = state(browser, input: true, output: true)
        let silent = SystemSnapshot()
        // 7 秒で一度戻るので、数え直す。
        let decisions = decide(
            browser, [(0, call), (3, silent), (7, call), (10, silent), (14, silent), (15, silent)])
        #expect(
            decisions == [.ongoing, .confirming, .ongoing, .confirming, .confirming, .ended(.audioStopped)])
    }

    /// 通話の合図があったアプリは、合図も消えたら、別の音が鳴っていても 15 秒で終わる（同じブラウザーでの動画の再生など）。
    @Test(arguments: ["Call in progress", "WebRTC has active PeerConnections"])
    func endsFifteenSecondsAfterTheCallSignDisappears(sign: String) {
        let call = state(browser, input: true, output: true, sign: sign)
        let video = state(browser, output: true)
        let decisions = decide(browser, [(0, call), (3, video), (17, video), (18, video)])
        #expect(decisions == [.ongoing, .confirming, .confirming, .ended(.signalLost)])
    }

    /// ミュートでマイクを放しても、合図か相手の音が続く間は録り続ける。
    @Test func mutedMeetingContinues() {
        let call = state(browser, input: true, output: true)
        let signed = state(browser, output: true, sign: webCall)
        #expect(decide(browser, [(0, call), (3, signed), (3600, signed)]).allSatisfy { $0 == .ongoing })
        let listening = state(browser, output: true)
        let decisions = decide(
            browser, [(0, call), (3, listening), (302, listening), (303, listening), (304, call)])
        #expect(decisions == [.ongoing, .ongoing, .ongoing, .ended(.microphoneReleased), .ongoing])
    }

    @Test func otherAppsDoNotKeepTheMeeting() {
        let music = state("example.music", output: true)
        let decisions = decide(
            browser, [(0, both(state(browser, input: true, output: true), music)), (3, music), (8, music)])
        #expect(decisions == [.ongoing, .confirming, .ended(.audioStopped)])
    }

    /// 音の一覧を読めないときは、止まったとは言えないので 15 秒待つ。
    @Test func unreadableAudioKeepsTheLongWait() {
        let unreadable = SystemSnapshot(audioProcesses: nil)
        let decisions = decide(
            browser,
            [(0, state(browser, input: true, output: true)), (3, unreadable), (17, unreadable), (18, unreadable)])
        #expect(decisions == [.ongoing, .confirming, .confirming, .ended(.signalLost)])
    }
}
