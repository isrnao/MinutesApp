import Foundation

/// 会議の検知。特定の会議アプリを名指しせず、どのアプリでも同じ決まりで見る。
/// 判定は純粋な処理にして、システムからの読み取り（IOKit・Core Audio）は外から渡す。

/// その時点のシステムの様子（ふだんは 3 秒ごとに読む）。
package struct SystemSnapshot: Sendable, Equatable {
    /// 電源の要求（`IOPMCopyAssertionsByProcess`）。
    package struct Assertion: Sendable, Equatable {
        package var appID: String
        package var name: String

        package init(appID: String, name: String) {
            self.appID = appID
            self.name = name
        }
    }

    /// 音を扱うプロセス（Core Audio の `kAudioHardwarePropertyProcessObjectList`）。
    package struct AudioProcess: Sendable, Equatable {
        /// 属するアプリ。ブラウザーなどは音を補助のプロセスで扱うので、いちばん外側のアプリにまとめる。
        package var appID: String
        package var pid: Int32
        package var isRunningInput: Bool
        /// 音の出力を動かしているか（流している音が無音でも true）。
        package var isRunningOutput: Bool

        package init(appID: String, pid: Int32, isRunningInput: Bool, isRunningOutput: Bool) {
            self.appID = appID
            self.pid = pid
            self.isRunningInput = isRunningInput
            self.isRunningOutput = isRunningOutput
        }
    }

    package var assertions: [Assertion]
    /// このアプリ自身は含めない。一覧を読めなければ nil。
    package var audioProcesses: [AudioProcess]?

    package init(assertions: [Assertion] = [], audioProcesses: [AudioProcess]? = []) {
        self.assertions = assertions
        self.audioProcesses = audioProcesses
    }
}

package struct DetectedMeeting: Sendable, Equatable {
    package var appID: String
    /// 音を扱っているプロセス（プロセスタップの起点）。
    package var pid: Int32

    package init(appID: String, pid: Int32) {
        self.appID = appID
        self.pid = pid
    }
}

/// 1 つのアプリの通話の様子。
struct CallSignals: Equatable {
    var input = false
    var output = false
    /// アプリが「通話中」と知らせている。
    var declared = false
    /// ブラウザーなどの通話の接続が開いている。会議のほかでも使われるので、これだけでは会議とみなさない。
    var connected = false
    /// 音の一覧を読めた。
    var isReadable = true

    init(_ appID: String, in snapshot: SystemSnapshot) {
        for process in snapshot.audioProcesses ?? [] where process.appID == appID {
            input = input || process.isRunningInput
            output = output || process.isRunningOutput
        }
        isReadable = snapshot.audioProcesses != nil
        for assertion in snapshot.assertions where assertion.appID == appID {
            let name = assertion.name.lowercased()
            declared = declared || name.contains("call in progress")
            connected = connected || name.contains("webrtc has active peerconnections")
        }
    }

    /// 会議の始まり。マイクと音の出力を同時に使っている。動画の再生（出力だけ）や音声入力（マイクだけ）は当たらない。
    /// マイクを切ったまま入った会議は、アプリが通話中と知らせているときだけ分かる。
    var startsMeeting: Bool { output && (input || declared) }

    /// 始まった会議が続いている。
    var continuesMeeting: Bool { input || declared || (connected && output) }
}

package struct MeetingDetector: Sendable {
    /// 何回続けて見えたら会議とみなすか（既定 2。3 秒ごとなので約 6 秒）。
    package static let confirmationCount = 2
    /// 会議を扱ったあと、同じアプリを見ない時間（5 秒）。
    package static let cooldown: Duration = .seconds(5)

    private var consecutiveHits: [String: Int] = [:]
    private var cooldownUntil: [String: ContinuousClock.Instant] = [:]

    // 手動停止した通話は、通常の終話条件を満たすまで自動で録り直さない。
    private var stopped: [String: MeetingEndPolicy] = [:]

    package init() {}

    package mutating func suppressUntilEnd(_ appID: String) {
        consecutiveHits[appID] = nil
        stopped[appID] = MeetingEndPolicy()
    }

    /// 1 回分を見る。会議が確定したら返す。
    package mutating func check(_ snapshot: SystemSnapshot, at now: ContinuousClock.Instant) -> DetectedMeeting? {
        for appID in stopped.keys.sorted() {
            if case .ended = stopped[appID]?.check(appID, in: snapshot, at: now) { stopped[appID] = nil }
        }
        var hits: [String: Int32] = [:]
        for process in snapshot.audioProcesses ?? [] where hits[process.appID] == nil {
            let appID = process.appID
            if stopped[appID] != nil { continue }
            if let until = cooldownUntil[appID], now < until { continue }
            if CallSignals(appID, in: snapshot).startsMeeting { hits[appID] = Self.pid(of: appID, in: snapshot) }
        }
        consecutiveHits = hits.keys.reduce(into: [:]) { $0[$1] = consecutiveHits[$1, default: 0] + 1 }
        for (appID, pid) in hits.sorted(by: { $0.key < $1.key })
        where consecutiveHits[appID, default: 0] >= Self.confirmationCount {
            return DetectedMeeting(appID: appID, pid: pid)
        }
        return nil
    }

    /// 会議を扱い終えたら呼ぶ（同じ会議をすぐに拾い直さないため）。
    package mutating func reset(handled appID: String?, at now: ContinuousClock.Instant) {
        consecutiveHits.removeAll()
        if let appID { cooldownUntil[appID] = now + Self.cooldown }
    }

    /// 相手の音を出しているプロセスを優先する。
    private static func pid(of appID: String, in snapshot: SystemSnapshot) -> Int32? {
        let processes = (snapshot.audioProcesses ?? []).filter { $0.appID == appID }
        return (processes.first(where: \.isRunningOutput) ?? processes.first)?.pid
    }
}

/// 会議の終わりの判定。
///
/// - 音の入力と出力が両方止まれば 5 秒で終わりとする。接続や機器の切り替えで一瞬途切れただけのときに、録音が 2 つに割れるのを防ぐ。
/// - マイクだけ止まり、相手の音が流れているときは、ミュートでマイクを放すアプリかもしれないので、録り続けて長く待つ。
///   通話の合図を出していたアプリなら、その合図も消えたことで終わりと分かるので、15 秒に縮める
///   （会議のあと、同じブラウザーで動画を見ているときなど）。
package struct MeetingEndPolicy: Sendable {
    package enum Decision: Sendable, Equatable {
        /// 会議が続いている。
        case ongoing
        /// 手がかりが消え、終わったかを確かめている。
        case confirming
        case ended(EndReason)
    }

    /// 終わりと決めた理由（ログに残す）。
    package enum EndReason: String, Sendable {
        case audioStopped
        case signalLost
        case microphoneReleased
    }

    private var inactiveSince: ContinuousClock.Instant?
    private var quietSince: ContinuousClock.Instant?
    /// この会議で、通話の合図（通話中の知らせか、通話の接続）を一度でも見たか。
    private var hasSeenCallSign = false

    package init() {}

    /// 1 回分を見る。
    package mutating func check(
        _ meeting: DetectedMeeting, in snapshot: SystemSnapshot, at now: ContinuousClock.Instant
    ) -> Decision {
        check(meeting.appID, in: snapshot, at: now)
    }

    mutating func check(_ appID: String, in snapshot: SystemSnapshot, at now: ContinuousClock.Instant) -> Decision {
        let signals = CallSignals(appID, in: snapshot)
        if signals.declared || signals.connected { hasSeenCallSign = true }
        guard !signals.continuesMeeting else {
            inactiveSince = nil
            quietSince = nil
            return .ongoing
        }
        let inactive = inactiveSince ?? now
        inactiveSince = inactive
        // 一覧を読めないときは、止まったとは言えない。
        quietSince = signals.isReadable && !signals.output ? quietSince ?? now : nil
        if let quietSince, now - quietSince >= Tuning.meetingEndQuietGrace { return .ended(.audioStopped) }
        if signals.output, !hasSeenCallSign {
            return now - inactive >= Tuning.meetingMutedGrace ? .ended(.microphoneReleased) : .ongoing
        }
        return now - inactive >= Tuning.meetingEndGrace ? .ended(.signalLost) : .confirming
    }
}
