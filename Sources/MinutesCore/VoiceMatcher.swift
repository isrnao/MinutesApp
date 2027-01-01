/// 会議の話者の声を、名前を付けた人の声と比べて名前を当てる。
package enum VoiceMatcher {
    /// 1 人分の候補。距離は 1−cos。
    package struct Candidate: Sendable, Equatable, Codable {
        package var name: String
        /// 覚えた声それぞれとの距離のうち、最も近いもの。
        package var sample: Float
        /// 声の平均との距離。平均が無ければ nil。
        package var centroid: Float?

        /// 並べるときの距離。2 つのうち近い方。
        package var distance: Float { min(sample, centroid ?? sample) }
    }

    package struct Match: Sendable, Equatable, Codable {
        /// 当てた名前。当たらなければラベルそのもの。
        package var assignedName: String
        /// 近い順の候補（3 人まで）。名前付けの画面の候補に使う。
        package var topCandidates: [Candidate]
        package var isMatched: Bool

        package init(assignedName: String, topCandidates: [Candidate], isMatched: Bool) {
            self.assignedName = assignedName
            self.topCandidates = topCandidates
            self.isMatched = isMatched
        }
    }

    /// 話者ごとに最も近い人を選び、十分に近く、次に近い人より `margin` 以上近いときだけ当てる。
    /// 同じ人に近い話者が何人もいれば、いちばん近い 1 人に当てる。残りの話者には、次に近い人を繰り上げて当てない
    /// （1 人の声が 2 つのラベルに分かれていると、別の人の名前が付くため）。候補としては出す。
    package static func match(
        embeddings: [String: [Float]],
        against stored: [KnownVoice],
        threshold: Float = Tuning.speakerMatchThreshold,
        margin: Float = Tuning.speakerMatchMargin
    ) -> [String: Match] {
        let people = stored.filter { !$0.isSynthetic }
        var matches: [String: Match] = [:]
        var closest: [String: (label: String, distance: Float)] = [:]
        // 距離が同じなら、先のラベルに当てる。
        for (label, voice) in embeddings.sorted(by: { $0.key < $1.key }) {
            let ranking = people.map { candidate($0, for: voice) }
                .filter { $0.distance < farthest }
                .sorted { $0.distance < $1.distance }
            matches[label] = Match(assignedName: label, topCandidates: Array(ranking.prefix(3)), isMatched: false)
            guard let best = ranking.first, best.distance < threshold,
                ranking.dropFirst().allSatisfy({ $0.distance - best.distance >= margin })
            else { continue }
            if let rival = closest[best.name], rival.distance <= best.distance { continue }
            closest[best.name] = (label, best.distance)
        }
        for (name, winner) in closest {
            matches[winner.label]?.assignedName = name
            matches[winner.label]?.isMatched = true
        }
        return matches
    }

    private static func candidate(_ known: KnownVoice, for voice: [Float]) -> Candidate {
        Candidate(
            name: known.name,
            sample: known.embeddings.map { cosineDistance(voice, $0) }.min() ?? .greatestFiniteMagnitude,
            centroid: known.average.map { cosineDistance(voice, $0.vector) })
    }

    /// 1−cos の最大の値。比べられない声に使うので、必ず外れる。
    static let farthest: Float = 2

    /// 1−cos。次元が違うか、長さが 0 なら `farthest`。
    package static func cosineDistance(_ a: [Float], _ b: [Float]) -> Float {
        func dot(_ x: [Float], _ y: [Float]) -> Float { zip(x, y).reduce(0) { $0 + $1.0 * $1.1 } }
        let lengths = dot(a, a).squareRoot() * dot(b, b).squareRoot()
        guard a.count == b.count, lengths > 0 else { return farthest }
        return 1 - dot(a, b) / lengths
    }
}
