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

    @Test func clampsMicDelay() {
        #expect(MicDelay.clamped(45) == 30)
        #expect(MicDelay.clamped(-31) == -30)
        #expect(MicDelay.clamped(0.12) == 0.12)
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
