import Foundation
import MinutesCore
import Testing

@testable import MinutesML

/// モデルを使わない計算の部品。
@Suite struct VoiceEmbedderMathTests {
    @Test func masksKeepOnlyFramesWithExactlyOneSpeaker() {
        // 3 枠 × 2 話者: 1 人だけ・2 人とも・誰もいない
        let masks = VoiceEmbedder.overlapExcludedMasks(
            predictions: [0.9, 0.1, 0.8, 0.7, 0.2, 0.3], speakerCount: 2, threshold: 0.5)
        #expect(masks == [[1, 0, 0], [0, 0, 0]])
    }

    @Test func picksMostActiveSlotsWithLowerSlotOnTie() {
        let slots = VoiceEmbedder.mostActiveSlots([[1, 1], [1, 1, 1], [0], [1, 1], [2, 2, 2]], limit: 3)
        #expect(slots == [4, 1, 0])
    }

    @Test func resamplesByNearestFrame() {
        #expect(VoiceEmbedder.resampled([1, 2, 3, 4], to: 2) == [1, 3])
        #expect(VoiceEmbedder.resampled([1, 2], to: 4) == [1, 1, 2, 2])
        #expect(VoiceEmbedder.resampled([], to: 3) == [0, 0, 0])
    }

    @Test func loopPadsToLength() {
        #expect(VoiceEmbedder.loopPadded([1, 2, 3], to: 7) == [1, 2, 3, 1, 2, 3, 1])
        #expect(VoiceEmbedder.loopPadded([], to: 2) == [0, 0])
    }

    @Test func activityThresholdIsInclusive() {
        #expect(VoiceEmbedder.isActive([Float](repeating: 1, count: 10)))
        #expect(!VoiceEmbedder.isActive([Float](repeating: 1, count: 9)))
        #expect(!VoiceEmbedder.isActive([]))
    }

    /// モデルがある環境だけで動く。区切りごとに声を計算した人数と、声の特徴が付く話者を確かめる。
    @Test(.enabled(if: FileManager.default.fileExists(atPath: VoiceEmbedderMathTests.model.path)))
    func embedsOnlySpeakersWithEnoughSpeech() async throws {
        var state: UInt64 = 11
        func noise() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(state >> 40) / Float(1 << 24) * 2 - 1
        }
        // 34 秒。1 つ目の区切りは 2 人、2 つ目は無音、3 つ目は 3 人（1 人は短すぎる）、最後は 4 秒の端数。
        let audio = (0..<(34 * 16_000)).map { index in
            noise() * 0.2 * Float(sin(Double(index) * 0.002) + 1.2)
        }
        var predictions = [Float](repeating: 0, count: 3_400 * 4)
        func speak(_ slot: Int, _ frames: Range<Int>) { for frame in frames { predictions[frame * 4 + slot] = 0.9 } }
        speak(0, 0..<400)
        speak(1, 500..<900)
        speak(2, 2_000..<2_300)
        speak(0, 2_400..<2_800)
        speak(3, 2_900..<2_910)
        speak(1, 3_050..<3_390)
        let activity = SpeakerActivity(
            predictions: predictions, speakerCount: 4, frameSeconds: 0.01, onsetThreshold: 0.5)
        let embedder = try await VoiceEmbedder.load(from: Self.model)
        let embeddings = try embedder.speakerEmbeddings(audio: audio, activity: activity)
        #expect(Set(embeddings.keys) == ["SPEAKER_0", "SPEAKER_1", "SPEAKER_2"])
        for vector in embeddings.values {
            #expect(vector.count == 448)
            #expect(abs(vector.reduce(Float(0)) { $0 + $1 * $1 } - 1) < 0.0001)
        }
        #expect(embedder.measured.windows == [1, 1, 2, 0])
        #expect(embedder.measured.firstInference != nil)
        #expect(embedder.measured.inference > .zero)
    }

    private static let model = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".deps/models-v3/voice")

    @Test func centersMelBandsBeforeExtendingShortClips() throws {
        let frames = [Float](repeating: 1, count: 80) + [Float](repeating: 5, count: 80)
        let output = try VoiceEmbedder.centeredFeatures(frames)
        #expect(output.count == 32 * 80)
        #expect(output.prefix(80).allSatisfy { $0 == -2 })
        #expect(output.dropFirst(80).allSatisfy { $0 == 2 })
        #expect(throws: VoiceEmbedderError.unexpectedModel) { try VoiceEmbedder.centeredFeatures([0]) }
    }

    @Test func rejectsInvalidCalibration() {
        #expect(throws: VoiceEmbedderError.unexpectedModel) { try VoiceCalibration(data: Data()) }
        let bad = Data(repeating: 255, count: (192 * 193 + 256 * 257) * 4)
        #expect(throws: VoiceEmbedderError.unexpectedModel) { try VoiceCalibration(data: bad) }
    }

    @Test func normalizesAndRejectsBrokenVectors() {
        #expect(VoiceEmbedder.normalized([3, 4]) == [0.6, 0.8])
        #expect(VoiceEmbedder.normalized([0, 0]) == nil)
        #expect(VoiceEmbedder.normalized([.nan, 1]) == nil)
    }

    @Test func averagesThenNormalizes() {
        let result = VoiceEmbedder.averaged(sums: ["SPEAKER_0": [2, 0]], counts: ["SPEAKER_0": 2])
        #expect(result["SPEAKER_0"] == [1, 0])
    }
}
