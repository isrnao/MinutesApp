import CoreML
import Foundation
import MinutesCore

/// 枠ごとの話者の確率（話者分離の出力）。声の特徴の計算に使う。
struct SpeakerActivity: Sendable {
    /// 枠の数 × 話者の数を 1 列に並べたもの（枠ごとに話者の数だけ続く）。
    var predictions: [Float]
    var speakerCount: Int
    var frameSeconds: Float
    var onsetThreshold: Float
}

/// 同時に話していない部分を話者ごとに集め、CAM++ と WeSpeaker の両方に同じ波形を渡す。
/// SpeakerDiarizer の actor 内で使う。ファイルの取得やキャッシュの書き換えは行わない。
final class VoiceEmbedder {
    static let windowSamples = 160_000
    static let speakersPerWindow = 3
    static let minimumActivity: Float = 10
    private static let maskFrames = 589
    private let preprocessor: MLModel
    private let camp: MLModel
    private let weSpeaker: MLModel
    private let calibration: VoiceCalibration
    private(set) var measured = DiarizationBatch.Voice()

    private init(preprocessor: MLModel, camp: MLModel, weSpeaker: MLModel, calibration: VoiceCalibration) {
        self.preprocessor = preprocessor
        self.camp = camp
        self.weSpeaker = weSpeaker
        self.calibration = calibration
    }

    static func load(from url: URL) async throws -> VoiceEmbedder {
        let start = ContinuousClock.now
        let calibration = try VoiceCalibration(
            data: Data(contentsOf: url.appendingPathComponent(ModelLocations.calibration)))
        func loadModel(_ name: String) async throws -> MLModel {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuOnly
            return try await MLModel.load(contentsOf: url.appendingPathComponent(name), configuration: configuration)
        }
        let embedder = try await VoiceEmbedder(
            preprocessor: loadModel(ModelLocations.preprocessor),
            camp: loadModel(ModelLocations.camp), weSpeaker: loadModel(ModelLocations.weSpeaker),
            calibration: calibration)
        embedder.measured.load = ContinuousClock.now - start
        return embedder
    }

    func speakerEmbeddings(audio: [Float], activity: SpeakerActivity) throws -> [String: [Float]] {
        let start = ContinuousClock.now
        let inferred = measured.inference
        defer { measured.prepare += ContinuousClock.now - start - (measured.inference - inferred) }
        let masks = Self.overlapExcludedMasks(
            predictions: activity.predictions, speakerCount: activity.speakerCount, threshold: activity.onsetThreshold)
        guard let frameCount = masks.first?.count, frameCount > 0, activity.frameSeconds > 0 else { return [:] }
        let samplesPerFrame = max(1, Int((activity.frameSeconds * 16_000).rounded()))
        let framesPerWindow = max(1, Self.windowSamples / samplesPerFrame)
        var pending = Array(repeating: [Float](), count: masks.count)
        var batch: [(slot: Int, samples: [Float])] = []
        var sums: [String: [Float]] = [:]
        var counts: [String: Int] = [:]

        func flush() throws {
            guard !batch.isEmpty else { return }
            try Task.checkCancellation()
            let embeddings = try autoreleasepool { try predict(batch.map(\.samples)) }
            for (item, vector) in zip(batch, embeddings) {
                guard let vector else { continue }
                let label = SpeakerLabel.numbered(item.slot)
                // 短い端数が、十分な長さの発言と同じ重みにならないようにする。
                let weighted = vector.map { $0 * Float(item.samples.count) }
                sums[label] = sums[label].map { zip($0, weighted).map(+) } ?? weighted
                counts[label, default: 0] += item.samples.count
            }
            batch.removeAll(keepingCapacity: true)
        }

        for start in stride(from: 0, to: frameCount, by: framesPerWindow) {
            try Task.checkCancellation()
            let end = min(start + framesPerWindow, frameCount)
            let windowMasks = masks.map { Array($0[start..<end]) }
            var active = 0
            for slot in Self.mostActiveSlots(windowMasks, limit: Self.speakersPerWindow) {
                let mask = windowMasks[slot]
                guard Self.isActive(Self.resampled(mask, to: Self.maskFrames)) else { continue }
                active += 1
                for frame in start..<end where masks[slot][frame] > 0 {
                    let offset = frame * samplesPerFrame
                    guard offset < audio.count else { break }
                    pending[slot].append(contentsOf: audio[offset...].prefix(samplesPerFrame))
                }
                if pending[slot].count >= Self.windowSamples {
                    batch.append((slot, Array(pending[slot].prefix(Self.windowSamples))))
                    pending[slot].removeFirst(Self.windowSamples)
                    if batch.count == Self.speakersPerWindow { try flush() }
                }
            }
            measured.windows[active] += 1
        }
        for slot in pending.indices where pending[slot].count >= 2_720 {
            batch.append((slot, pending[slot]))
            if batch.count == Self.speakersPerWindow { try flush() }
        }
        try flush()
        return Self.averaged(sums: sums, counts: counts)
    }

    /// WeSpeaker は 3 行固定。短い音声は繰り返して埋め、元の長さだけを集計する。
    private func predict(_ clips: [[Float]]) throws -> [[Float]?] {
        let start = ContinuousClock.now
        defer {
            let elapsed = ContinuousClock.now - start
            measured.inference += elapsed
            if measured.firstInference == nil { measured.firstInference = elapsed }
        }
        let n = Self.windowSamples
        let frames = Self.maskFrames
        var wave = [Float](repeating: 0, count: 3 * n)
        var mask = [Float](repeating: 0, count: 3 * frames)
        for (i, clip) in clips.enumerated() {
            wave.replaceSubrange(i * n..<(i + 1) * n, with: Self.loopPadded(clip, to: n))
            let filled = (frames * clip.count + n / 2) / n
            for j in 0..<filled { mask[i * frames + j] = 1 }
        }
        let vectors = try Self.output(
            weSpeaker,
            [
                "waveform": Self.array(wave, shape: [3, n]), "mask": Self.array(mask, shape: [3, frames]),
            ])
        guard vectors.count == 3 * 256 else { throw VoiceEmbedderError.unexpectedModel }
        return try clips.enumerated().map { i, clip in
            try Task.checkCancellation()
            let features = try Self.output(
                preprocessor,
                [
                    "waveform": Self.array(clip.map { $0 * 32768 }, shape: [1, clip.count])
                ], name: "features")
            let centered = try Self.centeredFeatures(features)
            let vector = try Self.output(camp, ["feats": Self.array(centered, shape: [1, centered.count / 80, 80])])
            return calibration.combine(camp: vector, weSpeaker: Array(vectors[(i * 256)..<((i + 1) * 256)]))
        }
    }

    /// CAM++ v2 はメル帯域ごとの平均を引いた 32 枠以上の入力を取る。
    static func centeredFeatures(_ features: [Float]) throws -> [Float] {
        guard !features.isEmpty, features.count.isMultiple(of: 80) else { throw VoiceEmbedderError.unexpectedModel }
        let frames = features.count / 80
        var means = [Float](repeating: 0, count: 80)
        for i in features.indices { means[i % 80] += features[i] }
        // 1 つの式にまとめると、Swift 6.2 では型の推論が時間切れになる。
        return (0..<(max(32, frames) * 80)).map { (i: Int) -> Float in
            let bin = i % 80
            let frame = min(i / 80, frames - 1)
            let mean: Float = means[bin] / Float(frames)
            return features[frame * 80 + bin] - mean
        }
    }

    private static func array(_ values: [Float], shape: [Int]) throws -> MLMultiArray {
        let result = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
        result.withUnsafeMutableBufferPointer(ofType: Float.self) { pointer, _ in
            _ = pointer.initialize(from: values)
        }
        return result
    }

    private static func output(_ model: MLModel, _ inputs: [String: MLMultiArray], name: String = "embedding") throws
        -> [Float]
    {
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
        guard let array = output.featureValue(for: name)?.multiArrayValue else {
            throw VoiceEmbedderError.unexpectedModel
        }
        if array.dataType == .float32, let first = array.shape.first, let stride = array.strides.first,
            first.intValue * stride.intValue == array.count
        {
            return array.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(array.count)) }
        }
        return (0..<array.count).map { array[$0].floatValue }
    }

    // MARK: 計算の部品（モデルを使わない。テストする）

    /// 声を計算するだけの長さがあるか（標本を合わせた後の印の合計）。
    static func isActive(_ mask: [Float]) -> Bool { mask.reduce(0, +) >= minimumActivity }

    static func overlapExcludedMasks(predictions: [Float], speakerCount: Int, threshold: Float) -> [[Float]] {
        guard speakerCount > 0, !predictions.isEmpty else { return [] }
        let frameCount = predictions.count / speakerCount
        guard frameCount > 0 else { return [] }
        var masks = Array(repeating: [Float](repeating: 0, count: frameCount), count: speakerCount)
        for frame in 0..<frameCount {
            let base = frame * speakerCount
            var activeSlot = -1
            var activeCount = 0
            for slot in 0..<speakerCount where predictions[base + slot] >= threshold {
                activeCount += 1
                activeSlot = slot
                if activeCount > 1 { break }
            }
            if activeCount == 1 { masks[activeSlot][frame] = 1 }
        }
        return masks
    }

    /// 印の合計が大きい順に `limit` 人。同じ合計なら番号の小さい順。
    static func mostActiveSlots(_ masks: [[Float]], limit: Int) -> [Int] {
        let activity: [(slot: Int, sum: Float)] = masks.indices.map { slot in
            (slot, masks[slot].reduce(Float(0), +))
        }
        let ordered = activity.sorted { lhs, rhs in
            lhs.sum != rhs.sum ? lhs.sum > rhs.sum : lhs.slot < rhs.slot
        }
        return ordered.prefix(limit).map(\.slot)
    }

    /// 最も近い枠で `count` 枠に合わせる。
    static func resampled(_ mask: [Float], to count: Int) -> [Float] {
        guard !mask.isEmpty, count > 0 else { return [Float](repeating: 0, count: max(0, count)) }
        return (0..<count).map { mask[min($0 * mask.count / count, mask.count - 1)] }
    }

    static func loopPadded(_ values: [Float], to count: Int) -> [Float] {
        guard !values.isEmpty else { return [Float](repeating: 0, count: count) }
        var out: [Float] = []
        out.reserveCapacity(count)
        while out.count < count { out.append(contentsOf: values.prefix(count - out.count)) }
        return out
    }

    static func normalized(_ vector: [Float]) -> [Float]? {
        guard vector.allSatisfy(\.isFinite) else { return nil }
        let norm = vector.reduce(into: Float(0)) { $0 += $1 * $1 }.squareRoot()
        guard norm > 1e-9 else { return nil }
        return vector.map { $0 / norm }
    }

    static func averaged(sums: [String: [Float]], counts: [String: Int]) -> [String: [Float]] {
        Dictionary(
            uniqueKeysWithValues: sums.map { label, sum in
                let mean = sum.map { $0 / Float(counts[label] ?? 1) }
                return (label, normalized(mean) ?? mean)
            })
    }

}

enum VoiceEmbedderError: Error {
    case unexpectedModel
}
