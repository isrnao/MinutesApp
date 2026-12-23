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

/// ReDimNet2 B3 で、話者ごとの声の特徴を計算する。actor（`SpeakerDiarizer`）の中でだけ使う。
///
/// 1. 枠ごとに、確率が onset 以上の話者がちょうど 1 人のときだけ、その話者の印を 1 にする（重なりを除く）。
/// 2. 10 秒（16 万標本）ずつ進み、その区切りで印の合計が大きい 3 人まで計算する。
/// 3. 印は最も近い枠で 589 枠に合わせる。短い区切りは、音声と印を繰り返して詰める。印の合計が 10 未満なら 0 のベクトル。
/// 4. 区切りごとに L2 正規化し、話者ごとに平均して、もう一度 L2 正規化する。
final class VoiceEmbedder {
    static let windowSamples = 160_000
    static let embeddingDimension = 192
    static let speakersPerWindow = 3
    static let minimumActivity: Float = 10

    private let model: MLModel
    let maskFrameCount: Int
    /// 読み込みからの内訳。複数の音声を処理したら足し合わせる。
    private(set) var measured = DiarizationBatch.Voice()

    private init(model: MLModel, maskFrameCount: Int) {
        self.model = model
        self.maskFrameCount = maskFrameCount
    }

    /// GPU で読む。Neural Engine（fp16）では値が壊れる。
    static func load(from url: URL) async throws -> VoiceEmbedder {
        let start = ContinuousClock.now
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        let model = try await MLModel.load(contentsOf: url, configuration: configuration)
        guard
            let shape = model.modelDescription.inputDescriptionsByName["mask"]?.multiArrayConstraint?.shape,
            shape.count == 2, shape[1].intValue > 0
        else { throw VoiceEmbedderError.unexpectedModel }
        let embedder = VoiceEmbedder(model: model, maskFrameCount: shape[1].intValue)
        embedder.measured.load = ContinuousClock.now - start
        return embedder
    }

    /// 話者（`SPEAKER_<番号>`）ごとの声の特徴。計算できなかった話者は入らない。
    func speakerEmbeddings(audio: [Float], activity: SpeakerActivity) throws -> [String: [Float]] {
        let start = ContinuousClock.now
        let inferred = measured.inference
        // 推論以外を準備として数える。
        defer { measured.prepare += ContinuousClock.now - start - (measured.inference - inferred) }
        let masks = Self.overlapExcludedMasks(
            predictions: activity.predictions, speakerCount: activity.speakerCount, threshold: activity.onsetThreshold)
        let frameCount = masks.first?.count ?? 0
        guard frameCount > 0 else { return [:] }
        // Float で計算した長さに合わせる（Float の枠の長さを Double にして割る。0.01 秒なら 1,000 枠）。
        let framesPerWindow = max(1, Int(10.0 / Double(activity.frameSeconds)))

        var sums: [String: [Float]] = [:]
        var counts: [String: Int] = [:]
        let sampleStarts = stride(from: 0, to: audio.count, by: Self.windowSamples)
        let frameStarts = stride(from: 0, to: frameCount, by: framesPerWindow)
        for (sampleStart, frameStart) in zip(sampleStarts, frameStarts) {
            try Task.checkCancellation()
            let window = audio[sampleStart...].prefix(Self.windowSamples)
            let windowMasks = masks.map { Array($0[frameStart...].prefix(framesPerWindow)) }
            let slots = Self.mostActiveSlots(windowMasks, limit: Self.speakersPerWindow)
            let windowInput = slots.map { Self.resampled(windowMasks[$0], to: maskFrameCount) }
            let embeddings = try embeddings(audio: window, masks: windowInput)
            measured.windows[windowInput.count(where: Self.isActive)] += 1
            for (index, slot) in slots.enumerated() {
                let embedding = embeddings[index]
                guard !embedding.allSatisfy({ $0 == 0 }) else { continue }
                let label = "SPEAKER_\(slot)"
                sums[label] = sums[label].map { zip($0, embedding).map(+) } ?? embedding
                counts[label, default: 0] += 1
            }
        }
        return Self.averaged(sums: sums, counts: counts)
    }

    /// 1 つの区切りで、印ごとに 1 回モデルを呼ぶ。
    private func embeddings(audio: ArraySlice<Float>, masks: [[Float]]) throws -> [[Float]] {
        let zero = [Float](repeating: 0, count: Self.embeddingDimension)
        guard !audio.isEmpty else { return masks.map { _ in zero } }
        let n = Self.windowSamples
        let waveform = try MLMultiArray(shape: [1, n as NSNumber], dataType: .float32)
        let wave = Self.loopPadded(Array(audio.prefix(n)), to: n)
        waveform.withUnsafeMutableBufferPointer(ofType: Float.self) { pointer, _ in
            _ = pointer.initialize(from: wave)
        }
        // 音声が埋める印の枠の数を求め、その部分を繰り返して窓に詰める。
        let filledFrames = min((maskFrameCount * min(audio.count, n) + n / 2) / n, maskFrameCount)
        return try masks.map { mask in
            guard Self.isActive(mask) else { return zero }
            let frames = Self.loopPadded(Array(mask.prefix(filledFrames)), to: maskFrameCount)
            let maskArray = try MLMultiArray(shape: [1, maskFrameCount as NSNumber], dataType: .float32)
            maskArray.withUnsafeMutableBufferPointer(ofType: Float.self) { pointer, _ in
                _ = pointer.initialize(from: frames)
            }
            return try predict(waveform: waveform, mask: maskArray) ?? zero
        }
    }

    /// 1 回の推論。正規化できない値なら nil。
    private func predict(waveform: MLMultiArray, mask: MLMultiArray) throws -> [Float]? {
        let start = ContinuousClock.now
        defer {
            let elapsed = ContinuousClock.now - start
            measured.inference += elapsed
            if measured.firstInference == nil { measured.firstInference = elapsed }
        }
        let output = try model.prediction(
            from: MLDictionaryFeatureProvider(dictionary: [
                "waveform": MLFeatureValue(multiArray: waveform),
                "mask": MLFeatureValue(multiArray: mask),
            ]))
        guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue else {
            throw VoiceEmbedderError.unexpectedModel
        }
        return Self.normalized(Self.floats(embedding))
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

    /// 出力をポインターでまとめて読む（要素ごとの NSNumber で読まない）。
    /// 出力は [1, 192] の Float32 で、要素は連続して並ぶ。Float32 でなければ添字で読む。
    private static func floats(_ array: MLMultiArray) -> [Float] {
        guard array.dataType == .float32 else { return (0..<array.count).map { array[$0].floatValue } }
        return array.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(array.count)) }
    }
}

enum VoiceEmbedderError: Error {
    case unexpectedModel
}
