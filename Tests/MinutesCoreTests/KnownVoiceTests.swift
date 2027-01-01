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
        let result = VoiceMatcher.match(embeddings: ["話者1": unit(10)], against: stored)
        #expect(result["話者1"]?.assignedName == "田中")
        #expect(result["話者1"]?.isMatched == true)
        #expect(result["話者1"]?.topCandidates.map(\.name) == ["田中", "佐藤"])
    }

    @Test func rejectsAboveThreshold() {
        let stored = [KnownVoice(name: "田中", embeddings: [unit(0)])]
        // 現在の照合しきい値を少し超える。
        let result = VoiceMatcher.match(
            embeddings: ["話者1": unit(distanceDegrees(Double(Tuning.speakerMatchThreshold) + 0.02))],
            against: stored)
        #expect(result["話者1"]?.assignedName == "話者1")
        #expect(result["話者1"]?.isMatched == false)
    }

    @Test func rejectsWhenRunnerUpIsTooClose() {
        let stored = [
            KnownVoice(name: "田中", embeddings: [unit(0)]),
            KnownVoice(name: "佐藤", embeddings: [unit(30)]),
        ]
        // 15 度: 両方とも距離 0.034。差が 0.15 未満なので当てない。
        let result = VoiceMatcher.match(embeddings: ["話者1": unit(15)], against: stored)
        #expect(result["話者1"]?.isMatched == false)
    }

    /// 1 人の名前は 1 人だけに、ラベルの順ではなく声の近い方に付ける。
    @Test func oneNameGoesToTheClosestVoice() {
        let stored = [KnownVoice(name: "田中", embeddings: [unit(0)])]
        let result = VoiceMatcher.match(
            embeddings: ["話者1": unit(40), "話者2": unit(5), "話者3": unit(5)], against: stored)
        #expect(result["話者1"]?.isMatched == false)
        #expect(result["話者2"]?.assignedName == "田中")
        #expect(result["話者3"]?.isMatched == false)
        #expect(result["話者1"]?.topCandidates.map(\.name) == ["田中"])
    }

    /// 当てた人に近い別の話者を、次に近い人だと決めつけない。
    @Test func takenNameDoesNotPromoteTheRunnerUp() {
        let stored = [
            KnownVoice(name: "田中", embeddings: [unit(0)]),
            KnownVoice(name: "佐藤", embeddings: [unit(60)]),
        ]
        let result = VoiceMatcher.match(embeddings: ["話者1": unit(2), "話者2": unit(10)], against: stored)
        #expect(result["話者1"]?.assignedName == "田中")
        #expect(result["話者2"]?.isMatched == false)
        #expect(result["話者2"]?.topCandidates.map(\.name) == ["田中", "佐藤"])
    }

    /// 声の似た 2 人がどちらも出席していれば、はっきりした方が決まったあとで、もう片方も決まる。
    @Test func settledPersonNoLongerConfusesTheRest() {
        let stored = [
            KnownVoice(name: "田中", embeddings: [unit(0)]),
            KnownVoice(name: "佐藤", embeddings: [unit(50)]),
        ]
        // 話者1 は佐藤に近いが、田中とも紛らわしい。
        let alone = VoiceMatcher.match(embeddings: ["話者1": unit(30)], against: stored)
        #expect(alone["話者1"]?.isMatched == false)
        let both = VoiceMatcher.match(embeddings: ["話者1": unit(30), "話者2": unit(-10)], against: stored)
        #expect(both["話者2"]?.assignedName == "田中")
        #expect(both["話者1"]?.assignedName == "佐藤")
        // どちらも紛らわしければ、どちらにも当てない。
        let unclear = VoiceMatcher.match(embeddings: ["話者1": unit(26), "話者2": unit(24)], against: stored)
        #expect(unclear.values.allSatisfy { !$0.isMatched })
    }

    @Test func usesCloserOfSamplesAndCentroid() {
        let stored = [KnownVoice(name: "田中", embeddings: [unit(80)], average: .init(unit(5)))]
        let result = VoiceMatcher.match(embeddings: ["話者1": unit(0)], against: stored)
        #expect(result["話者1"]?.assignedName == "田中")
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
        let result = VoiceMatcher.match(embeddings: ["話者1": unit(0)], against: stored)
        #expect(result["話者1"]?.isMatched == false)
        #expect(result["話者1"]?.topCandidates.isEmpty == true)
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

    @Test func shortVoicesNeverEnterTheAverage() {
        func update(_ stored: [KnownVoice], _ voice: [Float], seconds: Double) -> [KnownVoice] {
            VoiceMemory.update(
                stored, mapping: ["A": "田中"], embeddings: ["A": voice], speakingTimes: ["A": seconds], now: now
            ).speakers
        }
        let short = update(update([], [1, 0], seconds: 1), [1, 0], seconds: 2)
        #expect(short[0].average == nil)
        #expect(short[0].embeddings.count == 2)
        let long = update(short, [0, 1], seconds: 10)
        #expect(long[0].average == .init([0, 1]))
        #expect(update(long, [1, 0], seconds: 1)[0].average == .init([0, 1]))
    }

    @Test func skipsUnnamedExcludedAndBrokenVoices() {
        let outcome = VoiceMemory.update(
            [],
            mapping: ["相手側の話者1": "相手側の話者1", "マイク側の話者1": "自分", "相手側の話者2": "佐藤"],
            embeddings: ["相手側の話者1": [1, 0], "マイク側の話者1": [0, 1], "相手側の話者2": [.nan, 0]],
            speakingTimes: [:],
            excludedLabels: ["マイク側の話者1"],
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
