import MinutesCore

/// マイクの音が届き続けているかの見張り。
///
/// マイクは、だれも話していなくても、消音にしていても音が届き続ける。届かないのは、エンジンが動いているつもりのまま
/// 止まったとき（相手側は、会議アプリが音を出すまで何も届かないのが正常なので、同じ見方はできない）。
struct MicArrivals {
    /// 最後に音が届いた時刻。初めは録音を始めた時刻。
    private var lastSound: SuspendingClock.Instant
    /// 音を待ち始めた時刻。音が届くか、機器を組み立てるたびに数え直す。
    private var waitingSince: SuspendingClock.Instant
    /// 作り直しても音が届かないまま、続けて作り直した回数。
    private var attempts = 0
    private var longestGap: Duration = .zero

    init(at now: SuspendingClock.Instant) { (lastSound, waitingSince) = (now, now) }

    /// 音が届かないままか。時刻だけで決めるので、機器の操作が戻ってこないときも分かる。
    func isLost(at now: SuspendingClock.Instant) -> Bool { now - lastSound >= Tuning.microphoneLostAfter }

    /// 途切れて、音が欠けた所があるか。録音を止めてから読む。
    var hasGap: Bool { longestGap >= Tuning.microphoneArrivalLimit }
    /// 録音のあいだに、一度でも `isLost` になったか。録音を止めてから読む。
    var wasLost: Bool { longestGap >= Tuning.microphoneLostAfter }

    /// 音が届いた。
    mutating func arrived(at now: SuspendingClock.Instant) {
        stopped(at: now)
        (lastSound, waitingSince) = (now, now)
        attempts = 0
    }

    /// 機器を組み立てた。
    mutating func built(at now: SuspendingClock.Instant) { waitingSince = now }

    /// 録音を止めた。最後に音が届いてからの長さも、途切れに数える。
    mutating func stopped(at now: SuspendingClock.Instant) { longestGap = max(longestGap, now - lastSound) }

    /// 止まっていて、作り直すときか。届かないままなら、次に作り直すまでの間を倍ずつ空ける。
    mutating func shouldRebuild(at now: SuspendingClock.Instant) -> Bool {
        guard now - waitingSince >= Tuning.microphoneArrivalLimit * (1 << min(attempts, 4)) else { return false }
        waitingSince = now
        attempts += 1
        return true
    }
}

/// 3 チャンネル以上で届くマイクの音を、決まった倍率で大きくする。
///
/// 内蔵マイクは、ほかのアプリが音声処理を使っている間、3 つのマイクの生の音に切り替わり、声がとても小さく届く。
/// 音量を追いかけて動かすと、エコー除去が相手の声の大きさを覚えられないので、倍率は変えない。
/// 音が割れるほど大きいときだけ下げ、そのあとは下げたままにする（ふつうの大きさで届く機器では、ほとんど上げないことになる）。
struct MultiChannelMicBoost {
    private static let peakLimit: Float = 0.9
    private(set) var factor = Tuning.multiChannelMicBoost

    mutating func apply(to samples: [Float]) -> [Float] {
        let peak = samples.lazy.map(abs).max() ?? 0
        if peak * factor > Self.peakLimit { factor = max(1, Self.peakLimit / peak) }
        return samples.map { $0 * factor }
    }
}
