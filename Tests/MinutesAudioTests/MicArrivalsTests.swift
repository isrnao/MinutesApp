import MinutesCore
import Testing

@testable import MinutesAudio

@Suite struct MicArrivalsTests {
    private let start = SuspendingClock.now
    private func at(_ seconds: Double) -> SuspendingClock.Instant { start + .seconds(seconds) }

    @Test func steadyArrivalsAreLeftAlone() {
        var arrivals = MicArrivals(at: start)
        for second in 1...60 {
            arrivals.arrived(at: at(Double(second)))
            let rebuild = arrivals.shouldRebuild(at: at(Double(second) + 0.9))
            #expect(!rebuild)
        }
        #expect(!arrivals.isLost && !arrivals.hasStopped && !arrivals.wasLost)
    }

    /// 1 回の作り直しで戻れば案内は出さず、欠けたことだけを残す。
    @Test func oneRebuildIsEnough() {
        var arrivals = MicArrivals(at: start)
        arrivals.arrived(at: at(10))
        let checks = [14.9, 15].map { arrivals.shouldRebuild(at: at($0)) }
        #expect(checks == [false, true])
        arrivals.built(at: at(15.2))
        arrivals.arrived(at: at(16))
        #expect(arrivals.hasStopped && !arrivals.isLost && !arrivals.wasLost)
    }

    /// 届かないままなら知らせ、作り直す間を空けていく。音が戻れば案内は消え、記録は残る。
    @Test func repeatedFailuresAreReportedAndSlowDown() {
        var arrivals = MicArrivals(at: start)
        var rebuilds: [Int] = []
        for second in 1...400 {
            if arrivals.shouldRebuild(at: at(Double(second))) { rebuilds.append(second) }
        }
        #expect(rebuilds == [5, 15, 35, 75, 155, 235, 315, 395])
        #expect(arrivals.isLost)
        arrivals.arrived(at: at(401))
        #expect(!arrivals.isLost && arrivals.wasLost)
    }
}

@Suite struct MultiChannelMicBoostTests {
    /// 小さい音は決まった倍率で上げる。無音と雑音でも倍率は動かない。
    @Test func quietVoiceIsRaisedByAFixedAmount() {
        var gain = MultiChannelMicBoost()
        #expect(gain.apply(to: [0, 0]) == [0, 0])
        #expect(gain.apply(to: [0.001, -0.002]) == [0.001 * gain.factor, -0.002 * gain.factor])
        #expect(gain.factor == Tuning.multiChannelMicBoost)
    }

    /// 割れるほど大きい音が来たら下げ、そのあとも上げ直さない。
    @Test func loudSoundLowersTheGainForGood() {
        var gain = MultiChannelMicBoost()
        let loud = gain.apply(to: [0.1, -0.3])
        #expect(loud.allSatisfy { abs($0) <= 0.9001 })
        let lowered = gain.factor
        #expect(abs(lowered - 3) < 0.001)
        #expect(gain.apply(to: [0.01]) == [0.01 * lowered])
        // ふつうより大きい音でも、元の大きさより小さくはしない。
        #expect(gain.apply(to: [1]) == [1])
    }
}
