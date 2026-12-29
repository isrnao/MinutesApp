import Foundation
import MinutesCore
import MinutesPipeline
import Observation

/// 録音の聞き返しの状態。ウインドウに 1 つだけ持つ。
///
/// 準備・移動・再生の開始は後から終わるので、そのたびに番号を振り、今の要求と一致する知らせだけを反映する。
/// 録音の開始や会議の切り替えのあとに、古い知らせで音が戻らないようにするため。
@Observable
final class PlaybackModel {
    enum Phase: Equatable {
        /// 音源が無いか、まだ選んでいない。
        case empty
        case preparing
        case ready
        case playing
        case paused
        case ended
        case failed(AudioProblem)
    }

    /// 実際の音・時計・機器とのつなぎ。
    struct Environment {
        var makeEngine: @MainActor () -> any PlaybackEngine = { AVPlaybackEngine() }
        var duration: @concurrent @Sendable (MeetingFile) async -> Result<Double, AudioProblem> = AudioProbe.duration
        var timeline: @concurrent @Sendable (SavedMeeting) async -> PlaybackTimeline = AudioProbe.timeline
        /// 再生している間だけ持つ監視。
        var watchOutput: @MainActor (@escaping @MainActor () -> Void) -> any PlaybackWatch = OutputDeviceWatch.init
        var watchAway: @MainActor (@escaping @MainActor () -> Void) -> any PlaybackWatch = AwayWatch.init
    }

    static let rates = [1.0, 1.25, 1.5, 2.0]

    /// 会議に残っている録音。
    private(set) var files: [RecordingTrack: MeetingFile] = [:]
    private(set) var track: RecordingTrack?
    private(set) var phase: Phase = .empty
    /// 再生できないと分かった音源。
    private(set) var problems: [RecordingTrack: AudioProblem] = [:]
    /// 選んだ音源の長さ（秒）。調べ終えるまで nil。
    private(set) var duration: Double?
    /// 選んだ音源のファイルの中の位置（秒）。
    private(set) var position = 0.0
    /// スライダーを動かしている間の、離したら移る位置。
    private(set) var scrubbing: Double?
    private(set) var rate = 1.0
    /// 位置や停止の理由の案内。
    private(set) var notice: String?
    /// 録音の準備から仕上げまでの間。再生を始められない。
    private(set) var isRecording = false
    /// 再生するつもりか。実際に音が出るまでの間も true。
    private(set) var wantsPlay = false
    /// 話者の試聴と音を重ねないよう、再生の直前に呼ぶ。
    @ObservationIgnored var willPlay: (() -> Void)?

    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private var engine: (any PlaybackEngine)?
    @ObservationIgnored private var isLoaded = false
    private var timeline: PlaybackTimeline?
    @ObservationIgnored private var preparation: Task<Void, Never>?
    /// 音源の番号。別の会議・別の音源・閉じる操作で進める。
    @ObservationIgnored private var generation = 0
    /// 移動の番号。最後に頼んだ移動だけが、再生の続きを始められる。
    @ObservationIgnored private var seekID = 0
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var resumesAfterScrub = false
    @ObservationIgnored private var watches: [any PlaybackWatch] = []

    init(environment: Environment = Environment()) {
        self.environment = environment
    }

    var displayedPosition: Double { scrubbing ?? position }
    var canControl: Bool { duration != nil }
    var canPlay: Bool { duration != nil && !isRecording }
    /// 文字起こしの時刻から移動できるか。音源を選んでいて、位置の対応を確定できるときだけ。
    var canJump: Bool {
        guard duration != nil, let track else { return false }
        return timeline?.fileTime(atMeetingTime: 0, in: track) != nil
    }

    // MARK: - 会議と音源

    /// 会議を開く。音は出さない。
    func load(_ meeting: SavedMeeting) {
        unload()
        files = Self.tracks(in: meeting)
        // 無ければ、マイクなどへ勝手に替えずに選んでもらう。
        track = files[.mix] == nil ? nil : .mix
        prepare(meeting)
    }

    /// 同じ会議を読み直した。同じファイルなら再生を続け、差し替えか消失なら止める。
    func update(_ meeting: SavedMeeting) {
        let old = files
        files = Self.tracks(in: meeting)
        guard let track else {
            if files[.mix] != nil, old[.mix] == nil {
                self.track = .mix
                prepare(meeting)
            }
            return
        }
        if let current = old[track]?.identity, files[track]?.identity == current {
            // 止まっている間に改名されたら、次の再生で新しい場所から開き直す。
            if !wantsPlay, old[track]?.url != files[track]?.url { release() }
            // 改名しても、開いているファイルは同じ。片付けのために準備を止めていたら、続きから調べる。
            if preparation == nil, duration == nil, case .preparing = phase { prepare(meeting, at: position) }
            return
        }
        let hadPlayed = position > 0 || wantsPlay
        release()
        (duration, position, scrubbing) = (nil, 0, nil)
        if files[track] == nil {
            self.track = nil
            phase = .empty
        } else {
            prepare(meeting)
        }
        if hadPlayed { notice = "録音ファイルが変わったため停止しました" }
    }

    /// 音源を替える。同じ会議の時刻へ移り、止めて待つ。
    func select(_ new: RecordingTrack, in meeting: SavedMeeting) {
        guard files[new] != nil else { return }
        if new == track, case .failed = phase {} else if new == track { return }
        let old = displayedPosition
        let meetingTime = track.flatMap { timeline?.meetingTime(atFileTime: old, in: $0) }
        release()
        track = new
        (duration, position, scrubbing, notice) = (nil, 0, nil, nil)
        if let target = meetingTime.flatMap({ timeline?.fileTime(atMeetingTime: $0, in: new) }) {
            prepare(meeting, at: old > 0 ? target : max(0, target))
        } else {
            prepare(meeting)
            if old > 0 { notice = "前の音源との対応を確かめられないため、先頭から再生します" }
        }
    }

    /// 別の会議を選んだ、保存先を変えた、閉じた。音を止め、ファイルを手放す。
    func unload() {
        release()
        (files, track, timeline, problems) = ([:], nil, nil, [:])
        (duration, position, scrubbing, notice) = (nil, 0, nil, nil)
        phase = .empty
    }

    /// ウインドウを閉じた。速さもはじめに戻す。
    func close() {
        unload()
        rate = 1
        engine = nil
    }

    /// 録音をゴミ箱へ移す前に、ファイルと監視だけを手放す。移さなかったときのために、位置と音源は残す。
    func release() {
        pause()
        generation += 1
        seekID += 1
        isSeeking = false
        preparation?.cancel()
        preparation = nil
        if isLoaded { engine?.unload() }
        isLoaded = false
    }

    private static func tracks(in meeting: SavedMeeting) -> [RecordingTrack: MeetingFile] {
        var files: [RecordingTrack: MeetingFile] = [:]
        for track in RecordingTrack.allCases { files[track] = meeting.files[MeetingFileKind(track)] }
        return files
    }

    /// 音源の一覧に添える、再生できない理由。中身を読まずに分かるものと、選んで分かったもの。
    func problem(of track: RecordingTrack) -> AudioProblem? {
        if let problem = problems[track] { return problem }
        guard let file = files[track] else { return .missing }
        guard let identity = file.identity else { return .noPermission }
        return identity.isPlaceholder ? .notDownloaded : identity.size == 0 ? .empty : nil
    }

    /// 長さと時刻の対応を調べる。`AVPlayer` への登録は、再生を頼まれるまでしない。
    private func prepare(_ meeting: SavedMeeting, at target: Double = 0) {
        generation += 1
        let current = generation
        let file = track.flatMap { files[$0] }
        phase = file == nil ? .empty : .preparing
        // 投げたままにする Task: このモデルが持ち、別の会議や音源に替えたら release() で取り消す。
        preparation?.cancel()
        preparation = Task { [weak self, environment] in
            let timeline = await environment.timeline(meeting)
            guard let self, !Task.isCancelled, current == self.generation else { return }
            self.timeline = timeline
            guard let file else {
                self.preparation = nil
                return
            }
            let result = await environment.duration(file)
            guard !Task.isCancelled, current == self.generation else { return }
            self.preparation = nil
            switch result {
            case .success(let seconds):
                if let track = self.track { self.problems[track] = nil }
                self.duration = seconds
                self.position = min(max(target, 0), seconds)
                if self.position != target { self.notice = Self.outOfRange(target) }
                self.phase = self.position > 0 ? .paused : .ready
            case .failure(let problem):
                self.fail(problem)
            }
        }
    }

    private static func outOfRange(_ target: Double) -> String {
        target < 0 ? "この音源は、その時刻より後に始まっています" : "この音源は、その時刻より前に終わっています"
    }

    // MARK: - 操作

    func togglePlay() { wantsPlay ? pause() : play() }

    func play() {
        guard canPlay, let duration, let track, let file = files[track], !wantsPlay, scrubbing == nil else { return }
        willPlay?()
        notice = nil
        wantsPlay = true
        phase = .preparing
        watches = [
            environment.watchOutput { [weak self] in self?.pause(notice: "出力先が変わったため一時停止しました") },
            environment.watchAway { [weak self] in self?.pause() },
        ]
        // 末尾で止まっていたら、先頭から。
        let restarts = position >= duration
        if restarts { position = 0 }
        let engine = engine ?? environment.makeEngine()
        self.engine = engine
        if !isLoaded {
            let current = generation
            engine.onEvent = { [weak self] event in
                guard let self, current == self.generation else { return }
                self.handle(event)
            }
            engine.load(file.url)
            engine.setRate(rate)
            isLoaded = true
            if position > 0 { move(to: position) }
        } else if restarts {
            move(to: 0)
        }
        if !isSeeking { start() }
    }

    func pause() { pause(notice: nil) }

    private func pause(notice: String?) {
        resumesAfterScrub = false
        guard wantsPlay else { return }
        wantsPlay = false
        stopWatching()
        engine?.pause()
        // 移動の途中なら、移る先をそのまま使う。
        if !isSeeking, scrubbing == nil, let engine, isLoaded { position = clamped(engine.currentTime) }
        phase = .paused
        if let notice { self.notice = notice }
    }

    /// 端で止まる。続けて押したら、直前に移った先から数える。
    func skip(_ seconds: Double) {
        guard scrubbing == nil else { return }
        seek(to: position + seconds)
    }

    func seek(to seconds: Double) {
        guard let duration else { return }
        notice = nil
        position = clamped(seconds)
        if position >= duration {
            finish()
        } else if phase == .ended || phase == .ready {
            phase = .paused
        }
        if isLoaded { move(to: position) }
    }

    /// 文字起こしの時刻を押した。止まっていれば移るだけ、再生中なら続ける。
    func jump(toMeetingTime seconds: Double) {
        guard canJump, scrubbing == nil, let track, let duration,
            let target = timeline?.fileTime(atMeetingTime: seconds, in: track)
        else { return }
        if (0...duration).contains(target) {
            seek(to: target)
        } else {
            pause()
            seek(to: target)
            notice = Self.outOfRange(target)
        }
    }

    func setRate(_ new: Double) {
        guard Self.rates.contains(new) else { return }
        rate = new
        if isLoaded { engine?.setRate(new) }
    }

    func beginScrub() {
        guard duration != nil, scrubbing == nil else { return }
        let resumes = wantsPlay
        pause()
        resumesAfterScrub = resumes
        scrubbing = position
    }

    func scrub(to seconds: Double) {
        guard scrubbing != nil else { return }
        scrubbing = clamped(seconds)
    }

    func endScrub() {
        guard let target = scrubbing else { return }
        scrubbing = nil
        // 動かしている間に録音が始まるか止められたら、続きを始めない。
        let resumes = resumesAfterScrub
        resumesAfterScrub = false
        seek(to: target)
        if resumes, phase != .ended { play() }
    }

    /// 録音の準備を始める前に呼ぶ。読み込みや移動の終わりを待たずに止める。
    func setRecording(_ recording: Bool) {
        guard recording != isRecording else { return }
        if recording { pause() }
        isRecording = recording
    }

    // MARK: - 部品とのやりとり

    private func clamped(_ seconds: Double) -> Double { min(max(seconds, 0), duration ?? 0) }

    private func start() {
        guard wantsPlay, !isRecording else { return }
        engine?.play(rate: rate)
    }

    private func move(to seconds: Double) {
        seekID += 1
        let current = seekID
        isSeeking = true
        engine?.seek(to: seconds) { [weak self] _ in
            guard let self, current == self.seekID else { return }
            self.isSeeking = false
            self.start()
        }
    }

    /// 末尾で止まる。次の会議へは進まない。
    private func finish() {
        if let duration { position = duration }
        wantsPlay = false
        stopWatching()
        engine?.pause()
        phase = .ended
    }

    private func stopWatching() {
        for watch in watches { watch.cancel() }
        watches = []
    }

    private func handle(_ event: PlaybackEvent) {
        switch event {
        case .playing:
            // 止めたあとに届いたら、もう一度止める。
            guard wantsPlay, !isRecording else {
                engine?.pause()
                return
            }
            phase = .playing
        case .time(let seconds):
            guard wantsPlay, !isSeeking else { return }
            position = clamped(seconds)
        case .stopped:
            if !isSeeking { pause() }
        case .ended:
            if !isSeeking, scrubbing == nil { finish() }
        case .failed:
            release()
            duration = nil
            fail(.unreadable)
        }
    }

    private func fail(_ problem: AudioProblem) {
        if let track { problems[track] = problem }
        phase = .failed(problem)
    }
}
