import Foundation
import MinutesCore
import Testing

@testable import MinutesAudio

@Suite struct EchoCancellerTests {
    private func window(_ reference: Float, _ reduction: Float) -> EchoReduction {
        EchoReduction(remoteLevel: reference, decibels: reduction)
    }

    @Test func acceptsOnlyConfirmedRemoval() {
        let active = (0..<10).map { _ in window(-20, 8) }
        let quiet = (0..<10).map { _ in window(-60, 0.5) }
        #expect(EchoRemoval(active + quiet) == .removed)
        #expect(EchoRemoval((0..<10).map { _ in window(-20, 2) } + quiet) == .tooWeak)
        #expect(EchoRemoval(active + (0..<10).map { _ in window(-60, -3) }) == .harmedQuiet)
        #expect(EchoRemoval(Array(active.prefix(5)) + quiet) == .unconfirmed)
    }

    @Test func fillPadsWithZeros() {
        var buffer = [Float](repeating: 9, count: 4)
        EchoCanceller.fill(&buffer, from: [1, 2, 3, 4, 5], start: 3)
        #expect(buffer == [4, 5, 0, 0])
    }

    private static let modelPath =
        ProcessInfo.processInfo.environment["MINUTES_TEST_ECHO_MODEL"]
        ?? ""

    /// テスト用のローカルモデルがある場合だけ動く。
    @Test(
        .enabled(
            if: FileManager.default.fileExists(
                atPath: EchoCancellerTests.modelPath)))
    func removesEchoOfReference() throws {
        var state: UInt64 = 7
        func noise() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(state >> 40) / Float(1 << 24) * 2 - 1
        }
        // 20 秒。相手側は 1 秒おきに話す。マイクには相手の声が 30ms 遅れて半分の大きさで入る。
        let count = 16_000 * 20
        let reference = (0..<count).map { index -> Float in (index / 16_000) % 2 == 0 ? noise() * 0.3 : 0 }
        let mic = (0..<count).map { index in index >= 480 ? reference[index - 480] * 0.5 : 0 }
        let result = try EchoCanceller.cancel(
            mic: mic, reference: reference, referenceLead: 0,
            modelPath: Self.modelPath)
        #expect(result.samples.count == mic.count)
        let active = result.windows.filter { $0.remoteLevel > -45 }.map(\.decibels).sorted()
        #expect(active[active.count / 2] > 6)
    }

    /// スレッド数を変えても、長さと波形が既定（3）と変わらない。
    @Test(.enabled(if: FileManager.default.fileExists(atPath: EchoCancellerTests.modelPath)), arguments: 0...4)
    func explicitThreadsKeepTheResult(threads: Int) throws {
        var state: UInt64 = 3
        func noise() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(state >> 40) / Float(1 << 24) * 2 - 1
        }
        let reference = (0..<(16_000 * 4)).map { index -> Float in (index / 16_000) % 2 == 0 ? noise() * 0.3 : 0 }
        let mic = reference.indices.map { index in index >= 480 ? reference[index - 480] * 0.5 : 0 }
        let standard = try EchoCanceller.cancel(
            mic: mic, reference: reference, referenceLead: 0, modelPath: Self.modelPath)
        let result = try EchoCanceller.cancel(
            mic: mic, reference: reference, referenceLead: 0, modelPath: Self.modelPath, threads: threads)
        #expect(result.samples.count == standard.samples.count)
        #expect(result.samples == standard.samples)
    }

    @Test func invalidThreadsAndModelsFailWithoutFallback() {
        for (path, threads) in [("/存在しないモデル", 2), (Self.modelPath, -1), (Self.modelPath, 33)] {
            #expect(throws: EchoCancellerError.modelLoadFailed) {
                try EchoCanceller.cancel(
                    mic: [0], reference: [0], referenceLead: 0, modelPath: path, threads: threads)
            }
        }
    }

    @Test func referenceOffsetMatchesExplicitAlignment() {
        let reference = (0..<16_104).map { Float($0 % 41) / 41 }
        let mic = [Float](repeating: 0.5, count: 16_200)
        for lead in [-20_000, -129, -1, 0, 1, 159, 20_000] {
            let shifted = lead < 0 ? [Float](repeating: 0, count: -lead) + reference : Array(reference.dropFirst(lead))
            for start in [0, 127, 16_000, 16_200] {
                var buffer = [Float](repeating: 9, count: 256)
                EchoCanceller.fill(&buffer, from: reference, start: start + lead)
                let expected = (start..<(start + buffer.count)).map { $0 < shifted.count ? shifted[$0] : 0 }
                #expect(buffer == expected)
            }
            let old = EchoCanceller.windows(mic: mic, reference: shifted, output: mic)
            let new = EchoCanceller.windows(mic: mic, reference: reference, output: mic, lead: lead)
            #expect(old == new)
        }
    }
}
