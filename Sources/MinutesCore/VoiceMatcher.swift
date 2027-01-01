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

        /// `name` の人の声と言えるほど近いか。当てたのがほかの話者でも true。
        package func resembles(_ name: String) -> Bool {
            topCandidates.contains { $0.name == name && $0.distance < Tuning.speakerMatchThreshold }
        }
    }

    /// 近い組から順に、話者に名前を当てる。十分に近く、紛らわしい人（近さの差が `margin` 未満の人）がいないときだけ当てる。
    ///
    /// - 当て終えた人は、残りの話者にとって紛らわしい人に数えない。声の似た 2 人が出席していても、片方が決まればもう片方も決まる。
    /// - いちばん近い人がほかの話者に決まったら、次に近い人を繰り上げて当てない。1 人の声が 2 つのラベルに分かれていると、
    ///   別の人の名前が付くため。候補としては出す。
    package static func match(
        embeddings: [String: [Float]],
        against stored: [KnownVoice],
        threshold: Float = Tuning.speakerMatchThreshold,
        margin: Float = Tuning.speakerMatchMargin
    ) -> [String: Match] {
        let people = stored.filter { !$0.isSynthetic }
        var matches: [String: Match] = [:]
        var undecided: [(label: String, best: Candidate, others: ArraySlice<Candidate>)] = []
        for (label, voice) in embeddings {
            let ranking = people.map { candidate($0, for: voice) }
                .filter { $0.distance < farthest }
                .sorted { $0.distance < $1.distance }
            matches[label] = Match(assignedName: label, topCandidates: Array(ranking.prefix(3)), isMatched: false)
            if let best = ranking.first, best.distance < threshold {
                undecided.append((label, best, ranking.dropFirst()))
            }
        }
        // 近い順。距離が同じなら、先のラベルから。
        undecided.sort { ($0.best.distance, $0.label) < ($1.best.distance, $1.label) }
        var taken: Set<String> = []
        // 1 人決まるたびに紛らわしい人が減るので、近い組から見直す。
        while let next = undecided.firstIndex(where: { _, best, others in
            others.allSatisfy { taken.contains($0.name) || $0.distance - best.distance >= margin }
        }) {
            let (label, best, _) = undecided.remove(at: next)
            matches[label]?.assignedName = best.name
            matches[label]?.isMatched = true
            taken.insert(best.name)
            undecided.removeAll { $0.best.name == best.name }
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
