import AVFoundation
import AppKit
import CoreAudio
import MinutesAudio
import MinutesCore
import MinutesPipeline

/// 音源を再生できない理由。
nonisolated enum AudioProblem: Error, Equatable {
    case missing, empty, notDownloaded, noPermission, unreadable

    var message: String {
        switch self {
        case .missing: "ファイルが見つかりません"
        case .empty: "音声が入っていません"
        case .notDownloaded: "この Mac にダウンロードされていません"
        case .noPermission: "ファイルを開く権限がありません"
        case .unreadable: "音声ファイルを読めません"
        }
    }
}

enum PlaybackEvent: Equatable {
    /// 実際に音が出始めた。
    case playing
    /// 頼んでいないのに止まった。
    case stopped
    case time(Double)
    case ended
    case failed
}

/// 音を出す部品。テストで差し替える。知らせは、今読み込んでいるファイルのものだけを送る。
protocol PlaybackEngine: AnyObject {
    var onEvent: ((PlaybackEvent) -> Void)? { get set }
    var currentTime: Double { get }
    func load(_ url: URL)
    /// ファイルを手放し、監視をすべて外す。
    func unload()
    func play(rate: Double)
    func pause()
    /// 再生中なら、今の速さを変える。止まっているときは再生を始めない。
    func setRate(_ rate: Double)
    /// 後から別の移動を頼むと、前の移動は `false` で終わる。
    func seek(to seconds: Double, completion: @escaping @MainActor (Bool) -> Void)
}

/// 1 つの `AVPlayer` を使い回す。長い会議でも、音声の全体をメモリに読まない。
final class AVPlaybackEngine: PlaybackEngine {
    var onEvent: ((PlaybackEvent) -> Void)?
    private let player = AVPlayer()
    private var observations: [NSKeyValueObservation] = []
    private var tokens: [any NSObjectProtocol] = []
    private var timeObserver: Any?
    /// 読み込むたびに増やす。前のファイルの、遅れて届いた知らせを捨てるため。
    private var generation = 0
    private var requested = false
    /// 読み込みが済む前に頼まれた移動。
    private var waitingSeek: (seconds: Double, completion: @MainActor (Bool) -> Void)?

    init(muted: Bool = false) {
        player.isMuted = muted
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .pause
    }

    var currentTime: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : 0
    }

    func load(_ url: URL) {
        unload()
        let current = generation
        let item = AVPlayerItem(asset: AVURLAsset(url: url, options: AudioProbe.options))
        // 速さを変えても声の高さを保つ。会話向けの方式。
        item.audioTimePitchAlgorithm = .timeDomain
        observations = [
            item.observe(\.status) { [weak self] _, _ in
                Task { @MainActor in self?.itemChanged(from: current) }
            },
            player.observe(\.timeControlStatus) { [weak self] _, _ in
                Task { @MainActor in self?.statusChanged(from: current) }
            },
        ]
        let events: [(Notification.Name, PlaybackEvent)] = [
            (AVPlayerItem.didPlayToEndTimeNotification, .ended),
            (AVPlayerItem.failedToPlayToEndTimeNotification, .failed),
        ]
        tokens = events.map { name, event in
            NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.send(event, from: current) }
            }
        }
        player.replaceCurrentItem(with: item)
    }

    func unload() {
        generation += 1
        requested = false
        waitingSeek = nil
        stopClock()
        for observation in observations { observation.invalidate() }
        observations = []
        for token in tokens { NotificationCenter.default.removeObserver(token) }
        tokens = []
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    func play(rate: Double) {
        requested = true
        player.defaultRate = Float(rate)
        player.play()
        startClock(rate: rate)
    }

    func pause() {
        requested = false
        stopClock()
        player.pause()
    }

    func setRate(_ rate: Double) {
        player.defaultRate = Float(rate)
        guard requested else { return }
        player.rate = Float(rate)
        startClock(rate: rate)
    }

    func seek(to seconds: Double, completion: @escaping @MainActor (Bool) -> Void) {
        guard player.currentItem?.status == .readyToPlay else {
            waitingSeek = (seconds, completion)
            return
        }
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 48_000), toleranceBefore: .zero, toleranceAfter: .zero
        ) { finished in
            Task { @MainActor in completion(finished) }
        }
    }

    private func send(_ event: PlaybackEvent, from source: Int) {
        guard source == generation else { return }
        if event == .ended || event == .failed {
            requested = false
            stopClock()
        }
        onEvent?(event)
    }

    private func itemChanged(from source: Int) {
        guard source == generation, let item = player.currentItem else { return }
        switch item.status {
        case .failed: send(.failed, from: source)
        case .readyToPlay:
            guard let seek = waitingSeek else { return }
            waitingSeek = nil
            self.seek(to: seek.seconds, completion: seek.completion)
        default: break
        }
    }

    private func statusChanged(from source: Int) {
        guard source == generation, requested else { return }
        switch player.timeControlStatus {
        case .playing: onEvent?(.playing)
        case .paused:
            // 末尾で止まったときは、終わりの知らせの方で扱う。
            guard let item = player.currentItem, item.duration.isNumeric,
                currentTime < item.duration.seconds - 0.05
            else { return }
            pause()
            onEvent?(.stopped)
        default: break
        }
    }

    /// 再生中だけ、位置を知らせる。間隔は音声の上の時間なので、速さに合わせて広げる。
    private func startClock(rate: Double) {
        stopClock()
        let current = generation
        let interval = CMTime(seconds: Tuning.playbackProgressInterval * rate, preferredTimescale: 1_000)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.send(.time(time.seconds), from: current) }
        }
    }

    private func stopClock() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
    }
}

/// 再生する前に、見出しだけを読んで調べる。
nonisolated enum AudioProbe {
    static var options: [String: Any] { [AVURLAssetPreferPreciseDurationAndTimingKey: true] }

    /// 音声の長さ（秒）。
    @concurrent static func duration(of file: MeetingFile) async -> Result<Double, AudioProblem> {
        guard let identity = file.identity else { return .failure(.noPermission) }
        guard !identity.isPlaceholder else { return .failure(.notDownloaded) }
        guard FileManager.default.fileExists(atPath: file.url.path) else { return .failure(.missing) }
        guard FileManager.default.isReadableFile(atPath: file.url.path) else { return .failure(.noPermission) }
        // 見出しだけの WAV を、壊れたものと分ける。
        guard let frames = try? AudioFileReader.frameCount(file.url) else { return .failure(.unreadable) }
        guard frames > 0 else { return .failure(.empty) }
        let asset = AVURLAsset(url: file.url, options: options)
        guard let (playable, duration) = try? await asset.load(.isPlayable, .duration), playable,
            duration.isNumeric, duration.seconds > 0
        else { return .failure(.unreadable) }
        return .success(duration.seconds)
    }

    /// 文字起こしの時刻と、音源ごとの位置の対応。
    @concurrent static func timeline(of meeting: SavedMeeting) async -> PlaybackTimeline {
        func frames(_ kind: MeetingFileKind) -> Int? {
            guard let file = meeting.files[kind], file.identity?.isPlaceholder == false else { return nil }
            return (try? AudioFileReader.frameCount(file.url)).map(Int.init)
        }
        // ずれが負のとき（仕上げで無音を足せなかった録音）だけ、長さが要る。
        let needsFrames = (meeting.micDelaySeconds ?? 0) < 0
        return PlaybackTimeline(
            micDelay: meeting.micDelaySeconds, appFrames: needsFrames ? frames(.appAudio) : nil,
            micFrames: needsFrames ? frames(.micAudio) : nil)
    }
}

/// 再生している間だけ使う監視。始めたら、必ず対で `cancel()` を呼ぶ。
protocol PlaybackWatch: AnyObject {
    func cancel()
}

/// 音の出る先が変わったことを知らせる（ヘッドホンが抜けて、会議の声がスピーカーから流れ続けるのを防ぐ）。
final class OutputDeviceWatch: PlaybackWatch {
    private let listener: AudioObjectPropertyListenerBlock
    private static var address: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    init(onChange: @escaping @MainActor () -> Void) {
        listener = { _, _ in MainActor.assumeIsolated { onChange() } }
        var address = Self.address
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
    }

    func cancel() {
        var address = Self.address
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
    }
}

/// スリープ、画面のロック、利用者の切り替え。どれも、席を離れたあとに会議の声を流し続けないため。
final class AwayWatch: PlaybackWatch {
    private var tokens: [(NotificationCenter, any NSObjectProtocol)] = []

    init(onAway: @escaping @MainActor () -> Void) {
        let workspace = NSWorkspace.shared.notificationCenter
        let names: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.willSleepNotification), (workspace, NSWorkspace.screensDidSleepNotification),
            (workspace, NSWorkspace.sessionDidResignActiveNotification),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")),
        ]
        tokens = names.map { center, name in
            (
                center,
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { onAway() }
                }
            )
        }
    }

    func cancel() {
        for (center, token) in tokens { center.removeObserver(token) }
        tokens = []
    }
}
