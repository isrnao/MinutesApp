import Foundation

/// 会議の検知。
/// 判定は純粋な処理にして、システムからの読み取り（IOKit・Core Audio・ウィンドウの一覧）は外から渡す。
public enum MeetingApp: String, Sendable, Codable, CaseIterable {
    case teams = "Microsoft Teams"
    case zoom = "Zoom"
    case slack = "Slack"

    package var bundleID: String {
        switch self {
        case .teams: "com.microsoft.teams2"
        case .zoom: "us.zoom.xos"
        case .slack: "com.tinyspeck.slackmacgap"
        }
    }
}

/// その時点のシステムの様子（ふだんは 3 秒ごとに読む）。
public struct SystemSnapshot: Sendable, Equatable {
    /// 電源の要求（`IOPMCopyAssertionsByProcess`）。
    public struct Assertion: Sendable, Equatable {
        public var pid: Int32
        public var processName: String
        public var name: String
        public var type: String

        public init(pid: Int32, processName: String, name: String, type: String) {
            self.pid = pid
            self.processName = processName
            self.name = name
            self.type = type
        }
    }

    /// 音を扱うプロセス（Core Audio の `kAudioHardwarePropertyProcessObjectList`）。
    public struct AudioProcess: Sendable, Equatable {
        public var bundleID: String
        public var pid: Int32
        public var isRunningInput: Bool
        /// 音の出力を動かしているか（流している音が無音でも true）。
        public var isRunningOutput: Bool

        public init(bundleID: String, pid: Int32, isRunningInput: Bool, isRunningOutput: Bool) {
            self.bundleID = bundleID
            self.pid = pid
            self.isRunningInput = isRunningInput
            self.isRunningOutput = isRunningOutput
        }
    }

    /// ウィンドウ（`CGWindowListCopyWindowInfo`。題名は画面収録の許可があるときだけ読める）。
    public struct Window: Sendable, Equatable {
        public var ownerName: String
        public var title: String
        public var width: Double
        public var height: Double

        public init(ownerName: String, title: String, width: Double, height: Double) {
            self.ownerName = ownerName
            self.title = title
            self.width = width
            self.height = height
        }
    }

    public var assertions: [Assertion]
    public var audioProcesses: [AudioProcess]
    public var windows: [Window]

    public init(assertions: [Assertion] = [], audioProcesses: [AudioProcess] = [], windows: [Window] = []) {
        self.assertions = assertions
        self.audioProcesses = audioProcesses
        self.windows = windows
    }
}

public struct DetectedMeeting: Sendable, Equatable, Codable {
    public var app: MeetingApp
    /// 会議名（アプリの名前の後ろを除いたもの）。分からなければ「<アプリ> Call」。
    public var title: String
    /// 音を出しているプロセス（プロセスタップの起点）。
    public var pid: Int32

    public init(app: MeetingApp, title: String, pid: Int32) {
        self.app = app
        self.title = title
        self.pid = pid
    }
}

public struct MeetingDetector: Sendable {
    /// 何回続けて見えたら会議とみなすか（既定 2。3 秒ごとなので約 6 秒）。
    public static let confirmationCount = 2
    /// 会議を扱ったあと、同じアプリを見ない時間（5 秒）。
    public static let cooldown: Duration = .seconds(5)

    public let watched: Set<MeetingApp>
    private var consecutiveHits: [MeetingApp: Int] = [:]
    private var cooldownUntil: [MeetingApp: ContinuousClock.Instant] = [:]

    // 手動停止した通話は、通常の終話条件を満たすまで自動で録り直さない。
    private var stopped: [MeetingApp: MeetingEndPolicy] = [:]

    package mutating func suppressUntilEnd(_ app: MeetingApp) {
        consecutiveHits[app] = nil
        stopped[app] = MeetingEndPolicy()
    }

    public init(watched: Set<MeetingApp>) {
        self.watched = watched
    }

    /// 1 回分を見る。会議が確定したら返す。
    public mutating func check(_ snapshot: SystemSnapshot, at now: ContinuousClock.Instant) -> DetectedMeeting? {
        var hits: [MeetingApp: Int32] = [:]
        for app in watched.sorted(by: { $0.rawValue < $1.rawValue }) {
            if let decision = stopped[app]?.check(app, in: snapshot, at: now) {
                if case .ended = decision { stopped[app] = nil }
                continue
            }
            if let until = cooldownUntil[app], now < until { continue }
            if let pid = Self.activePID(app, in: snapshot) { hits[app] = pid }
        }
        for app in hits.keys { consecutiveHits[app, default: 0] += 1 }
        for app in consecutiveHits.keys where hits[app] == nil { consecutiveHits[app] = 0 }
        for (app, pid) in hits.sorted(by: { $0.key.rawValue < $1.key.rawValue })
        where consecutiveHits[app, default: 0] >= Self.confirmationCount {
            return DetectedMeeting(app: app, title: Self.title(for: app, windows: snapshot.windows), pid: pid)
        }
        return nil
    }

    /// 会議を扱い終えたら呼ぶ（同じ会議をすぐに拾い直さないため）。
    public mutating func reset(handled app: MeetingApp?, at now: ContinuousClock.Instant) {
        consecutiveHits.removeAll()
        if let app { cooldownUntil[app] = now + Self.cooldown }
    }

    /// 録音中の会議が、まだ続いているか。
    public static func isActive(_ meeting: DetectedMeeting, in snapshot: SystemSnapshot) -> Bool {
        activePID(meeting.app, in: snapshot) != nil
    }

    // MARK: 決まり

    /// 会議の手がかりがあれば、そのプロセスの番号。
    static func activePID(_ app: MeetingApp, in snapshot: SystemSnapshot) -> Int32? {
        switch app {
        case .teams:
            // Teams は通話中に「call in progress」という名前の電源の要求を出す。
            let names: Set = [
                "MSTeams", "Microsoft Teams", "Microsoft Teams WebView", "Microsoft Teams (work or school)",
            ]
            return snapshot.assertions.first {
                names.contains($0.processName) && $0.name.lowercased().contains("call in progress")
            }?.pid
        case .zoom:
            // Zoom の要求の名前は仮のもの（"Describe Activity Type"）なので、要求の種類でも見る。
            return snapshot.assertions.first {
                $0.processName == "zoom.us"
                    && ($0.name.lowercased().contains("zoom")
                        || ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"].contains($0.type))
            }?.pid
        case .slack:
            // Slack のハドルは電源の要求を出さないので、マイクの使用で見る（ヘルパーのプロセスを含む）。
            return audioProcesses(of: .slack, in: snapshot).first { $0.isRunningInput }?.pid
        }
    }

    /// 会議アプリの音の様子。
    enum AudioState: Equatable {
        /// 入力か出力のどちらかを動かしている。
        case running
        /// 入力も出力も動かしていない。
        case stopped
        /// 一覧を読めなかった。
        case unknown
    }

    static func audioState(of app: MeetingApp, in snapshot: SystemSnapshot) -> AudioState {
        // 録音中は少なくともこのアプリ自身が一覧に載るので、空なら読み取りの失敗とみなす。
        guard !snapshot.audioProcesses.isEmpty else { return .unknown }
        let isRunning = audioProcesses(of: app, in: snapshot).contains { $0.isRunningInput || $0.isRunningOutput }
        return isRunning ? .running : .stopped
    }

    /// 会議アプリのプロセス（ヘルパーを含む）。
    private static func audioProcesses(
        of app: MeetingApp, in snapshot: SystemSnapshot
    ) -> [SystemSnapshot.AudioProcess] {
        let bundle =
            switch app {
            case .zoom: "us.zoom"  // 本体は us.zoom.xos、会議の部品は us.zoom.ZoomMeeting など。
            default: app.bundleID
            }
        return snapshot.audioProcesses.filter { $0.bundleID == bundle || $0.bundleID.hasPrefix(bundle + ".") }
    }

    struct TitleRules {
        var owners: Set<String>
        var meeting: [String]
        var idle: [String]
        var suffix: String?
    }

    static func rules(_ app: MeetingApp) -> TitleRules {
        switch app {
        case .teams:
            TitleRules(
                owners: ["Microsoft Teams", "Microsoft Teams (work or school)"],
                meeting: [#".+\s+\|\s+Microsoft Teams"#],
                idle: [
                    #"^Microsoft Teams$"#, #"^Microsoft Teams \(work or school\)$"#, #"^Chat \|"#, #"^Activity \|"#,
                    #"^Calendar \|"#, #"^Teams \|"#, #"^Files \|"#, #"^Assignments \|"#, #"^Settings \|"#,
                    #"^Calls \|"#,
                    #"^People \|"#, #"^Notifications \|"#,
                ],
                suffix: " | Microsoft Teams")
        case .zoom:
            TitleRules(
                owners: ["zoom.us"], meeting: [#"^Zoom Meeting$"#, #"^Zoom Webinar$"#, #".+\s*-\s*Zoom$"#],
                idle: [#"^Zoom$"#, #"^Zoom Workplace$"#, #"^Home$"#], suffix: " - Zoom")
        case .slack:
            TitleRules(owners: ["Slack"], meeting: [], idle: [], suffix: nil)
        }
    }

    /// 会議のウィンドウの題名。会議らしい題名を優先し、待ち受けの画面の題名は使わない。
    public static func title(for app: MeetingApp, windows: [SystemSnapshot.Window]) -> String {
        let rule = rules(app)
        let titles = windows.filter { rule.owners.contains($0.ownerName) }.map(\.title)
            .filter { !$0.isEmpty && $0 != app.rawValue && !matches(rule.idle, $0) }
        guard let title = titles.first(where: { matches(rule.meeting, $0) }) ?? titles.first else {
            return "\(app.rawValue) Call"
        }
        return rule.suffix.flatMap { title.hasSuffix($0) ? String(title.dropLast($0.count)) : nil } ?? title
    }

    private static func matches(_ patterns: [String], _ title: String) -> Bool {
        patterns.contains { title.range(of: $0, options: .regularExpression) != nil }
    }

}

/// 会議の終わりの判定。会議の手がかりが 15 秒見えなければ終わりとする。
/// 会議アプリの音の入力と出力も両方止まっていれば、5 秒に縮める。接続や機器の切り替えで一瞬途切れただけのときに、
/// 録音が 2 つに割れるのを防ぐため、どちらかが動いているうちは縮めない。
public struct MeetingEndPolicy: Sendable {
    public enum Decision: Sendable, Equatable {
        /// 会議が続いている。
        case ongoing
        /// 手がかりが消え、終わったかを確かめている。
        case confirming
        case ended(EndReason)
    }

    /// 終わりと決めた理由（ログに残す）。
    public enum EndReason: String, Sendable {
        case audioStopped
        case signalLost
    }

    private var inactiveSince: ContinuousClock.Instant?
    private var quietSince: ContinuousClock.Instant?
    /// この会議で、アプリの音を一度でも見たか。見えていないアプリは、止まったことも分からないので縮めない。
    private var hasSeenAudio = false

    public init() {}

    /// 1 回分を見る。
    public mutating func check(
        _ meeting: DetectedMeeting, in snapshot: SystemSnapshot, at now: ContinuousClock.Instant
    ) -> Decision {
        check(meeting.app, in: snapshot, at: now)
    }

    mutating func check(_ app: MeetingApp, in snapshot: SystemSnapshot, at now: ContinuousClock.Instant) -> Decision {
        let audio = MeetingDetector.audioState(of: app, in: snapshot)
        if audio == .running { hasSeenAudio = true }
        guard MeetingDetector.activePID(app, in: snapshot) == nil else {
            inactiveSince = nil
            quietSince = nil
            return .ongoing
        }
        let inactive = inactiveSince ?? now
        inactiveSince = inactive
        quietSince = hasSeenAudio && audio == .stopped ? quietSince ?? now : nil
        if let quietSince, now - quietSince >= Tuning.meetingEndQuietGrace { return .ended(.audioStopped) }
        return now - inactive >= Tuning.meetingEndGrace ? .ended(.signalLost) : .confirming
    }
}
