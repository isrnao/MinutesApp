import MinutesCore

/// マイクの音が届き続けているかの見張り。
///
/// マイクは、だれも話していなくても、消音にしていても音が届き続ける。届かないのは、エンジンが動いているつもりのまま
/// 止まったとき（相手側は、会議アプリが音を出すまで何も届かないのが正常なので、同じ見方はできない）。
struct MicArrivals {
    private var last: SuspendingClock.Instant
    /// 作り直しても音が届かないまま、続けて作り直した回数。
    private var attempts = 0
    /// 一度でも止まったか。作り直せても、間の音は欠けている。
    private(set) var hasStopped = false
    /// 一度でも、作り直しても届かなかったか。
    private(set) var wasLost = false

    init(at now: SuspendingClock.Instant) { last = now }

    /// 作り直しても届かないままか。
    var isLost: Bool { attempts > 1 }

    /// 音が届いた。
    mutating func arrived(at now: SuspendingClock.Instant) {
        last = now
        attempts = 0
    }

    /// 機器を組み立てた。最初の音が届くまでの時間は、ここから数える。
    mutating func built(at now: SuspendingClock.Instant) { last = now }

    /// 止まっていて、作り直すときか。届かないままなら、次に作り直すまでの間を倍ずつ空ける。
    mutating func shouldRebuild(at now: SuspendingClock.Instant) -> Bool {
        guard now - last >= Tuning.microphoneArrivalLimit * (1 << min(attempts, 4)) else { return false }
        last = now
        attempts += 1
        hasStopped = true
        wasLost = wasLost || isLost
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
