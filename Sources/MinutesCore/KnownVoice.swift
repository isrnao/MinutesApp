import Foundation

/// 名前を付けた人の声（`voices.json` の 1 件）。
package struct KnownVoice: Sendable, Equatable {
    /// 話した時間が十分だった声の平均と、その件数。
    package struct Average: Sendable, Equatable {
        package var vector: [Float]
        package var count: Int

        package init(_ vector: [Float], count: Int = 1) {
            self.vector = vector
            self.count = count
        }

        /// 覚えている声の平均。声が無いか、次元がそろわなければ nil。
        init?(of samples: [[Float]]) {
            guard let first = samples.first, !first.isEmpty, samples.allSatisfy({ $0.count == first.count })
            else { return nil }
            let sum = samples.dropFirst().reduce(first) { zip($0, $1).map(+) }
            self.init(sum.map { $0 / Float(samples.count) }, count: samples.count)
        }

        /// 声を 1 件足す。次元の違う声は平均に混ぜない。
        mutating func add(_ sample: [Float]) {
            guard sample.count == vector.count else { return }
            let weight = Float(count)
            vector = zip(vector, sample).map { ($0 * weight + $1) / (weight + 1) }
            count += 1
        }
    }

    /// 照合に使う声の次元（CAM++ の 192 ＋ WeSpeaker の 256）。
    package static let currentDimension = 448
    /// 専用モデル v2 の声の次元。照合にも学習にも使わず、登録し直すまでファイルに残す。
    package static let retiredDimension = 192
    /// 今の照合に使える声があるかどうか。
    package var hasCurrentVoice: Bool {
        embeddings.contains { $0.count == Self.currentDimension } || average?.vector.count == Self.currentDimension
    }

    package var name: String
    /// 最近の声。`Tuning.maxRecentVoiceSamples` 件まで、古い順。
    package var embeddings: [[Float]]
    package var average: Average?
    package var lastUsed: Date?
    package var useCount: Int
    /// 試験のために乱数の声で作った項目。照合には使わない。
    package var isSynthetic: Bool
    /// 声と同じ書き込みで確定する。仕上げ中に落ちて同じ会議を再開したときの二重反映を防ぐ。
    package var learningJobIDs: [UUID] = []

    package init(
        name: String, embeddings: [[Float]] = [], average: Average? = nil, lastUsed: Date? = nil, useCount: Int = 0,
        isSynthetic: Bool = false
    ) {
        (self.name, self.embeddings, self.average) = (name, embeddings, average)
        (self.lastUsed, self.useCount, self.isSynthetic) = (lastUsed, useCount, isSynthetic)
    }

    /// 確かめた声を覚える。平均は、`seconds` が短い声では動かさない。
    mutating func remember(_ sample: [Float], seconds: Double, at date: Date) {
        // 旧モデルの声は新しい声と混ぜない。名前と利用履歴は残す。
        embeddings.removeAll { $0.count != sample.count }
        if let old = average, old.vector.count != sample.count { average = nil }
        // 平均の無い古い項目は、覚えている声の平均から始める。
        average = average ?? Average(of: embeddings)
        if seconds >= Tuning.voiceAverageMinSeconds, !sample.isEmpty {
            if average == nil { average = Average(sample) } else { average?.add(sample) }
        }
        embeddings = (embeddings + [sample]).suffix(Tuning.maxRecentVoiceSamples)
        lastUsed = date
        useCount += 1
    }

    /// 声だけを忘れる。名前は残す。
    package mutating func forget() {
        embeddings = []
        average = nil
    }
}

extension KnownVoice: Codable {
    /// ファイルでの形。前の版で作ったファイルもそのまま読み書きできるよう、項目名と省き方を変えない。
    private struct Record: Codable {
        var name: String
        var embeddings: [[Float]]?
        /// 声を 1 つだけ持っていた頃の形。読むだけ。
        var embedding: [Float]?
        var centroid: [Float]?
        var centroidSampleCount: Int?
        var lastUsed: Date?
        var useCount: Int?
        var learningJobIDs: [UUID]?
        var isSynthetic: Bool?
    }

    package init(from decoder: any Decoder) throws {
        let record = try Record(from: decoder)
        self.init(
            name: record.name,
            embeddings: record.embeddings ?? record.embedding.map { [$0] } ?? [],
            average: record.centroid.map { Average($0, count: record.centroidSampleCount ?? 0) },
            lastUsed: record.lastUsed, useCount: record.useCount ?? 0, isSynthetic: record.isSynthetic ?? false)
        learningJobIDs = record.learningJobIDs ?? []
    }

    /// 0・false・空は書かない。
    package func encode(to encoder: any Encoder) throws {
        let count = average?.count ?? 0
        try Record(
            name: name, embeddings: embeddings, centroid: average?.vector,
            centroidSampleCount: count > 0 ? count : nil, lastUsed: lastUsed, useCount: useCount > 0 ? useCount : nil,
            learningJobIDs: learningJobIDs.isEmpty ? nil : learningJobIDs, isSynthetic: isSynthetic ? true : nil
        ).encode(to: encoder)
    }
}

extension [KnownVoice] {
    /// `voices.json` の中身を読む。日付は 2001-01-01 からの秒数。
    package static func decodeSpeakersFile(_ data: Data) throws -> [KnownVoice] {
        try JSONDecoder().decode(Self.self, from: data)
    }

    package func encodedSpeakersFile() throws -> Data { try JSONEncoder().encode(self) }
}
