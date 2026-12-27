import Foundation

/// 日本語の補正係数。モデルごとに平均と、正則化した白色化行列を行優先・リトルエンディアン Float32 で保存。
struct VoiceCalibration {
    private let values: [Float]
    private static let campSize = 192 * 193

    init(data: Data) throws {
        guard data.count == (Self.campSize + 256 * 257) * MemoryLayout<Float>.size else {
            throw VoiceEmbedderError.unexpectedModel
        }
        values = data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4).map { bytes.loadUnaligned(fromByteOffset: $0, as: Float.self) }
        }
        guard values.allSatisfy(\.isFinite) else { throw VoiceEmbedderError.unexpectedModel }
    }

    /// 正規化したベクトルを連結する。内積を取ると各モデルの類似度の加重平均（7 対 3）になる。
    func combine(camp: [Float], weSpeaker: [Float]) -> [Float]? {
        guard camp.count == 192, weSpeaker.count == 256,
            let first = transform(camp, offset: 0), let second = transform(weSpeaker, offset: Self.campSize)
        else { return nil }
        return first.map { $0 * sqrt(0.7) } + second.map { $0 * sqrt(0.3) }
    }

    private func transform(_ input: [Float], offset: Int) -> [Float]? {
        guard let unit = VoiceEmbedder.normalized(input) else { return nil }
        let n = unit.count
        let centered = unit.indices.map { unit[$0] - values[offset + $0] }
        var output = [Float](repeating: 0, count: n)
        for i in unit.indices {
            let row = offset + (i + 1) * n
            for j in unit.indices { output[i] += values[row + j] * centered[j] }
        }
        return VoiceEmbedder.normalized(output)
    }
}
