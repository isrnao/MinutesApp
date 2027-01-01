import Foundation
import Testing

@testable import MinutesCore

@Suite struct MicrophoneLeakTests {
    /// 決まった種から作る、話しているような音（0.3〜0.8 秒の音と無音が交互）。
    private func speechLike(seconds: Double, seed: UInt64) -> [Float] {
        var state = seed
        func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        let count = Int(seconds * 16_000)
        var out = [Float](repeating: 0, count: count)
        var index = 0
        var speaking = true
        while index < count {
            let length = Int((0.3 + next() * 0.5) * 16_000)
            let end = min(count, index + length)
            if speaking {
                for i in index..<end { out[i] = Float((next() * 2 - 1) * 0.3) }
            }
            index = end
            speaking.toggle()
        }
        return out
    }

    private func noise(seconds: Double, level: Float, seed: UInt64) -> [Float] {
        var state = seed
        return (0..<Int(seconds * 16_000)).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Float(state >> 40) / Float(1 << 24) * 2 - 1) * level
        }
    }

    @Test func detectsDelayedCopyOfRemoteInMic() throws {
        let app = speechLike(seconds: 60, seed: 1)
        let delay = 800  // 50ms
        let bleed = noise(seconds: 60, level: 0.01, seed: 2)
        let mic = app.indices.map { index in
            (index >= delay ? app[index - delay] * 0.3 : 0) + bleed[index]
        }
        let result = try #require(MicrophoneLeak(remote: app, mic: mic, sampleRate: 16_000))
        #expect(result.windowsScored == 6)
        #expect(result.isAffected)
    }

    @Test func independentSpeakersAreClean() throws {
        let app = speechLike(seconds: 60, seed: 3)
        let mic = speechLike(seconds: 60, seed: 4)
        let result = try #require(MicrophoneLeak(remote: app, mic: mic, sampleRate: 16_000))
        #expect(!result.isAffected)
    }

    @Test func silentOrShortTracksAreNotMeasured() {
        let app = speechLike(seconds: 30, seed: 5)
        #expect(
            MicrophoneLeak(remote: app, mic: [Float](repeating: 0, count: app.count), sampleRate: 16_000) == nil
        )
        #expect(MicrophoneLeak(remote: Array(app.prefix(16_000 * 9)), mic: app, sampleRate: 16_000) == nil)
    }

    @Test func onlyBrokenDelaysAreIgnored() {
        #expect(MicDelay.orZero(-1_800) == -1_800)
        #expect(MicDelay.orZero(0.12) == 0.12)
        #expect(MicDelay.orZero(1e12) == 0)
        #expect(MicDelay.orZero(.nan) == 0)
    }

    /// マイクに 0.3 倍で回り込んだ相手の声。マイクは `delay` 秒だけ遅れて始まった。
    private func leaking(_ app: [Float], delay: Int) -> [Float] {
        let start = delay * 16_000
        let bleed = noise(seconds: Double(app.count) / 16_000, level: 0.01, seed: 2)
        return app.indices.map { index in
            (app.indices.contains(index + start) ? app[index + start] * 0.3 : 0) + bleed[index]
        }
    }

    @Test(arguments: [45, -45])
    func longDelaysAreAlignedBeforeComparing(delay: Int) throws {
        let app = speechLike(seconds: 120, seed: 6)
        let mic = leaking(app, delay: delay)
        let result = try #require(
            MicrophoneLeak(remote: app, mic: mic, sampleRate: 16_000, micDelay: Double(delay)))
        #expect(result.windowsScored == 7)
        #expect(result.isAffected)
        // ずれを知らなければ、同じ声だと分からない。
        #expect(MicrophoneLeak(remote: app, mic: mic, sampleRate: 16_000)?.isAffected == false)
    }

    /// 相手が遅れて入った会議では、話し始めてからの区切りを調べる。
    @Test func waitingForTheOtherSideIsSkipped() throws {
        let app = [Float](repeating: 0, count: 65 * 16_000) + speechLike(seconds: 60, seed: 7)
        let mic = leaking(app, delay: 0)
        let result = try #require(
            MicrophoneLeak(remote: app, mic: mic, sampleRate: 16_000, maxSamples: 40 * 16_000))
        #expect(result.windowsScored == 4)
        #expect(result.isAffected)
    }

    @Test func boundedComparisonMatchesCopyIncludingFractionalWindow() throws {
        let app = speechLike(seconds: 40, seed: 31)
        let mic = speechLike(seconds: 39, seed: 42)
        let count = 16_000 * 32 + 111
        let prefix = try #require(
            MicrophoneLeak(
                remote: Array(app.prefix(count)), mic: Array(mic.prefix(count)), sampleRate: 16_000, micDelay: 0.125))
        let actual = MicrophoneLeak(
            remote: app, mic: mic, sampleRate: 16_000,
            micDelay: 0.125, maxSamples: count)
        #expect(actual == prefix)
        #expect(actual?.windowsScored == 3)
    }
}
