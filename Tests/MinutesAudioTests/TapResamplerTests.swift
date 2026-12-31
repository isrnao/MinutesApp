import Testing

@testable import MinutesAudio

struct TapResamplerTests {
    private static let chunk = 512
    private static let tone = (0..<chunk).map { Float($0 % 97 - 48) / 100 }

    /// `seconds` 秒分を、コールバックと同じ 512 標本ずつ渡す。`rate` は回ごとに測った周波数。
    private func run(
        _ resampler: inout TapResampler, seconds: Int, sampleRate: Int, rate: (Int) -> Double
    ) -> [Float] {
        (0..<(seconds * sampleRate / Self.chunk)).flatMap { index -> [Float] in
            switch resampler.convert(Self.tone, measuredRate: rate(index)) {
            case .samples(let samples): samples
            case .waiting, .failed: []
            }
        }
    }

    /// 実機では 1 秒に約 3 回、0.6 Hz までの幅で変わった。作り直していたときは、1 分で約 1,000 標本短くなった。
    @Test func smallRateChangesLoseNothing() {
        var steady = TapResampler()
        var wavering = TapResampler()
        let expected = run(&steady, seconds: 60, sampleRate: 48_000) { _ in 48_000 }
        let actual = run(&wavering, seconds: 60, sampleRate: 48_000) { 48_000 + Double($0 / 32 % 7) / 10 }
        #expect(actual == expected)
        #expect(abs(actual.count - 60 * 16_000) < 200)
    }

    /// 通話用の Bluetooth に切り替わると 24kHz になる。長さが実時間に合うこと。
    @Test func realRateChangeIsFollowed() {
        var resampler = TapResampler()
        let before = run(&resampler, seconds: 2, sampleRate: 48_000) { _ in 48_000.4 }
        let after = run(&resampler, seconds: 2, sampleRate: 24_000) { _ in 23_999.8 }
        #expect(abs(before.count - 32_000) < 400)
        #expect(abs(after.count - 32_000) < 400)
    }

    @Test func measuredRateSettlesOnTheRealOne() {
        #expect(TapResampler.rate(for: 47_700, current: nil) == 48_000)
        #expect(TapResampler.rate(for: 44_103, current: nil) == 44_100)
        #expect(TapResampler.rate(for: 44_103, current: 48_000) == 44_100)
        #expect(TapResampler.rate(for: 23_998, current: 48_000) == 24_000)
        // よくある周波数でなくても、揺れでは変えない。
        #expect(TapResampler.rate(for: 37_000, current: nil) == 37_000)
        #expect(TapResampler.rate(for: 37_000.5, current: 37_000) == 37_000)
    }
}
