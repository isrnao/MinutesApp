import Foundation
import Testing

@testable import MinutesCore

@Suite struct VoiceMatcherTests {
    /// 2 次元の単位ベクトル（角度で距離を決める）。1−cos(θ) が距離になる。
    private func unit(_ degrees: Double) -> [Float] {
        let radians = degrees * .pi / 180
        return [Float(cos(radians)), Float(sin(radians))]
    }

    private func distanceDegrees(_ distance: Double) -> Double { acos(1 - distance) * 180 / .pi }

    @Test func matchesWithinThresholdAndMargin() {
        let stored = [
            KnownVoice(name: "田中", embeddings: [unit(0)]),
            KnownVoice(name: "佐藤", embeddings: [unit(90)]),
        ]
        let result = VoiceMatcher.match(embeddings: ["SPEAKER_0": unit(10)], against: stored)
        #expect(result["SPEAKER_0"]?.assignedName == "田中")
        #expect(result["SPEAKER_0"]?.isMatched == true)
        #expect(result["SPEAKER_0"]?.topCandidates.map(\.name) == ["田中", "佐藤"])
    }

    @Test func rejectsAboveThreshold() {
        let stored = [KnownVoice(name: "田中", embeddings: [unit(0)])]
        // 現在の照合しきい値を少し超える。
        let result = VoiceMatcher.match(
            embeddings: ["SPEAKER_0": unit(distanceDegrees(Double(Tuning.speakerMatchThreshold) + 0.02))],
            against: stored)
        #expect(result["SPEAKER_0"]?.assignedName == "SPEAKER_0")
        #expect(result["SPEAKER_0"]?.isMatched == false)
    }

    @Test func rejectsWhenRunnerUpIsTooClose() {
        let stored = [
            KnownVoice(name: "田中", embeddings: [unit(0)]),
            KnownVoice(name: "佐藤", embeddings: [unit(30)]),
        ]
        // 15 度: 両方とも距離 0.034。差が 0.15 未満なので当てない。
        let result = VoiceMatcher.match(embeddings: ["SPEAKER_0": unit(15)], against: stored)
        #expect(result["SPEAKER_0"]?.isMatched == false)
    }

    @Test func oneNamePerMeetingInLabelOrder() {
        let stored = [KnownVoice(name: "田中", embeddings: [unit(0)])]
        let result = VoiceMatcher.match(
            embeddings: ["SPEAKER_1": unit(1), "SPEAKER_0": unit(2)], against: stored)
        // ラベルの順（SPEAKER_0 が先）に当てるので、SPEAKER_0 が田中になり、SPEAKER_1 には残らない。
        #expect(result["SPEAKER_0"]?.assignedName == "田中")
        #expect(result["SPEAKER_1"]?.assignedName == "SPEAKER_1")
    }

    @Test func usesCloserOfSamplesAndCentroid() {
        let stored = [KnownVoice(name: "田中", embeddings: [unit(80)], average: .init(unit(5)))]
        let result = VoiceMatcher.match(embeddings: ["SPEAKER_0": unit(0)], against: stored)
        #expect(result["SPEAKER_0"]?.assignedName == "田中")
    }

    @Test func newVoiceReplacesOnlyLegacyFeatures() throws {
        let old = [Float](repeating: 1, count: 192)
        let new = [Float](repeating: 1, count: 448)
        let record = KnownVoice(name: "登録済み", embeddings: [old], average: .init(old), useCount: 3)
        let now = Date()
        func update(_ saved: [KnownVoice], _ sample: [Float]) -> [KnownVoice] {
            VoiceMemory.update(
                saved, mapping: ["A": record.name], embeddings: ["A": sample],
                speakingTimes: ["A": 5], now: now
            ).speakers
        }
        let migrated = update([record], new)
        let person = try #require(migrated.first)
        #expect(person.name == record.name && person.useCount == 4)
        #expect(person.average == .init(new))
        #expect(person.embeddings == [new])
        #expect(update(migrated, old) == migrated)
    }

    @Test func skipsSyntheticAndDifferentDimension() {
        let stored = [
            KnownVoice(name: "試験", embeddings: [unit(0)], isSynthetic: true),
            KnownVoice(name: "古い声", embeddings: [[1, 0, 0]]),
        ]
        let result = VoiceMatcher.match(embeddings: ["SPEAKER_0": unit(0)], against: stored)
        #expect(result["SPEAKER_0"]?.isMatched == false)
        #expect(result["SPEAKER_0"]?.topCandidates.isEmpty == true)
        #expect(VoiceMatcher.cosineDistance([1, 0, 0], unit(0)) == 2)
        #expect(VoiceMatcher.cosineDistance([0, 0], [0, 0]) == 2)
    }
}

@Suite struct VoiceMemoryTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test func newSpeakerGetsCentroidOnlyWhenSpokeLongEnough() {
        let long = VoiceMemory.update(
            [], mapping: ["A": "田中"], embeddings: ["A": [1, 0]], speakingTimes: ["A": 3.0], now: now)
        #expect(
            long.speakers == [
                KnownVoice(
                    name: "田中", embeddings: [[1, 0]], average: .init([1, 0], count: 1), lastUsed: now,
                    useCount: 1)
            ])
        let short = VoiceMemory.update(
            [], mapping: ["A": "田中"], embeddings: ["A": [1, 0]], speakingTimes: ["A": 2.9], now: now)
        #expect(short.speakers.first?.average == nil)
    }

    @Test func keepsThreeRecentSamplesAndUpdatesCentroid() {
        let stored = [
            KnownVoice(
                name: "田中", embeddings: [[1, 0], [0, 1], [1, 1]], average: .init([1, 0], count: 1), useCount: 3)
        ]
        let outcome = VoiceMemory.update(
            stored, mapping: ["A": "田中"], embeddings: ["A": [0, 1]], speakingTimes: ["A": 10], now: now)
        let speaker = outcome.speakers[0]
        #expect(speaker.embeddings == [[0, 1], [1, 1], [0, 1]])
        #expect(speaker.average?.vector == [0.5, 0.5])
        #expect(speaker.average?.count == 2)
        #expect(speaker.useCount == 4)
        #expect(outcome.learned == ["田中"])
    }

    @Test func legacyEntryWithoutCentroidSeedsFromSamples() {
        let stored = [KnownVoice(name: "田中", embeddings: [[1, 0], [0, 1]])]
        let outcome = VoiceMemory.update(
            stored, mapping: ["A": "田中"], embeddings: ["A": [1, 1]], speakingTimes: ["A": 5], now: now)
        // 種は [0.5, 0.5]（2 件）、そこへ [1, 1] を足して 3 件の平均。
        #expect(outcome.speakers[0].average?.vector == [Float(2) / 3, Float(2) / 3])
        #expect(outcome.speakers[0].average?.count == 3)
    }

    @Test func skipsUnnamedExcludedAndBrokenVoices() {
        let outcome = VoiceMemory.update(
            [],
            mapping: ["R_SPEAKER_0": "R_SPEAKER_0", "M_SPEAKER_0": "自分", "R_SPEAKER_1": "佐藤"],
            embeddings: ["R_SPEAKER_0": [1, 0], "M_SPEAKER_0": [0, 1], "R_SPEAKER_1": [.nan, 0]],
            speakingTimes: [:],
            excludedLabels: ["M_SPEAKER_0"],
            now: now
        )
        #expect(outcome.speakers.isEmpty)
        #expect(outcome.learned.isEmpty)
        #expect(outcome.unusableVoice == ["佐藤"])
    }
}

@Suite struct KnownVoiceCodingTests {
    @Test func readsLegacySingleEmbedding() throws {
        let json = #"[{"name":"田中","embedding":[0.5,0.5]}]"#
        let speakers = try [KnownVoice].decodeSpeakersFile(Data(json.utf8))
        #expect(speakers == [KnownVoice(name: "田中", embeddings: [[0.5, 0.5]])])
    }

    @Test func omitsZeroCountsAndFalseFlags() throws {
        let data = try [KnownVoice(name: "田中", embeddings: [[1]])].encodedSpeakersFile()
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(Set(object[0].keys) == ["name", "embeddings"])
    }

    @Test func roundTripKeepsEverythingAndUsesReferenceDateSeconds() throws {
        let date = Date(timeIntervalSinceReferenceDate: 802_000_000.5)
        let speaker = KnownVoice(
            name: "佐藤", embeddings: [[0.1, 0.2]], average: .init([0.1, 0.2], count: 2),
            lastUsed: date, useCount: 5, isSynthetic: true)
        let data = try [speaker].encodedSpeakersFile()
        #expect(try [KnownVoice].decodeSpeakersFile(data) == [speaker])
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(object[0]["lastUsed"] as? Double == 802_000_000.5)
    }

    @Test func brokenVoiceFieldFailsInsteadOfDroppingIt() {
        let json = #"[{"name":"田中","embeddings":"壊れている"}]"#
        #expect(throws: (any Error).self) { try [KnownVoice].decodeSpeakersFile(Data(json.utf8)) }
    }
}
