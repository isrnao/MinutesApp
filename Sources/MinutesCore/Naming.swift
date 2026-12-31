import Foundation

/// 名前付けに渡すもの。照合の結果（当てた名前か、ラベルそのもの）と候補を持つ。
package struct NamingRequest: Sendable, Equatable, Codable {
    package var jobID: UUID
    /// 名前を決めるラベル（2 本の録音では、どちらの音声かの前置きが付いたもの）。並べたもの。
    package var labels: [String]
    /// 照合の結果。当たらなかったラベルは、名前がラベルそのもの。
    package var matches: [String: VoiceMatcher.Match]
    package var speakingTimes: [String: Double]
    /// 議事録から外す案（名前付けの画面で、はじめから印を付けておく）。自分の声を覚えていて、マイク側で自分の声に
    /// 当たらなかった話者（まわりの席の声の見込み）。自動の確定では使わない（自分の行を消さないため）。
    package var suggestedExclusions: Set<String>

    package init(
        jobID: UUID,
        labels: [String],
        matches: [String: VoiceMatcher.Match],
        speakingTimes: [String: Double],
        suggestedExclusions: Set<String> = []
    ) {
        self.jobID = jobID
        self.labels = labels
        self.matches = matches
        self.speakingTimes = speakingTimes
        self.suggestedExclusions = suggestedExclusions
    }

    private enum CodingKeys: String, CodingKey { case jobID, labels, matches, speakingTimes, suggestedExclusions }

    /// 前の版で保存した（`suggestedExclusions` の無い、前の呼び名の）ジョブも読めるようにする。
    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self = NamingRequest(
            jobID: try container.decode(UUID.self, forKey: .jobID),
            labels: try container.decode([String].self, forKey: .labels),
            matches: try container.decode([String: VoiceMatcher.Match].self, forKey: .matches),
            speakingTimes: try container.decode([String: Double].self, forKey: .speakingTimes),
            suggestedExclusions: try container.decodeIfPresent(Set<String>.self, forKey: .suggestedExclusions) ?? []
        ).relabeled { SpeakerLabel.current($0) }
    }

    /// ラベルを付け替える。照合で当たらなかったラベルは名前もラベルのままなので、一緒に替える。
    package func relabeled(_ label: (String) -> String) -> NamingRequest {
        func table<Value>(_ saved: [String: Value]) -> [String: Value] {
            Dictionary(saved.map { (label($0), $1) }, uniquingKeysWith: { first, _ in first })
        }
        return NamingRequest(
            jobID: jobID, labels: labels.map(label),
            matches: table(matches).mapValues { match in
                guard !match.isMatched else { return match }
                var match = match
                match.assignedName = label(match.assignedName)
                return match
            },
            speakingTimes: table(speakingTimes), suggestedExclusions: Set(suggestedExclusions.map(label)))
    }

    /// 照合の結果だけで決めた名前（自動確定・コマンド版の既定）。
    package var automaticNames: [String: String] {
        Dictionary(uniqueKeysWithValues: labels.map { ($0, matches[$0]?.assignedName ?? $0) })
    }
}

package struct NamingDecision: Sendable, Equatable, Codable {
    /// ラベルから名前へ。名前を付けなかったラベルは、名前がラベルそのもの。
    package var names: [String: String]
    /// 人が確かめたか。確かめた名前だけ声を覚える（自動確定では覚えない）。
    package var confirmedByUser: Bool
    /// 議事録から外すラベル（まわりの席の声など）。行を除き、声も覚えない。
    package var excluded: Set<String>

    package init(names: [String: String], confirmedByUser: Bool, excluded: Set<String> = []) {
        self.names = names
        self.confirmedByUser = confirmedByUser
        self.excluded = excluded
    }

    private enum CodingKeys: String, CodingKey { case names, confirmedByUser, excluded }

    /// 前の版で保存した（`excluded` の無い、前の呼び名の）ジョブも読めるようにする。
    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self = NamingDecision(
            names: try container.decode([String: String].self, forKey: .names),
            confirmedByUser: try container.decode(Bool.self, forKey: .confirmedByUser),
            excluded: try container.decodeIfPresent(Set<String>.self, forKey: .excluded) ?? []
        ).relabeled { SpeakerLabel.current($0) }
    }

    /// ラベルを付け替える。名前を付けなかったラベルは名前もラベルのままなので、一緒に替える。
    package func relabeled(_ label: (String) -> String) -> NamingDecision {
        NamingDecision(
            names: Dictionary(
                names.map { (label($0), $1 == $0 ? label($1) : $1) }, uniquingKeysWith: { first, _ in first }),
            confirmedByUser: confirmedByUser, excluded: Set(excluded.map(label)))
    }
}

/// 名前付けの決め方。コマンド版は引数と照合の結果で決め、アプリは画面で決める。
package protocol NamingResolver: Sendable {
    func resolve(_ request: NamingRequest) async -> NamingDecision
}

/// 照合の結果に、外から与えた名前を重ねて決める（コマンド版）。
package struct FixedNamingResolver: NamingResolver {
    private let overrides: [String: String]
    private let confirmed: Bool
    private let excluded: Set<String>

    /// - Parameters:
    ///   - overrides: ラベルから名前へ（`--names`）。
    ///   - confirmed: 声を覚えてよいか（`--learn`）。
    ///   - excluded: 議事録から外すラベル（`--exclude`）。
    package init(overrides: [String: String] = [:], confirmed: Bool = false, excluded: Set<String> = []) {
        self.overrides = overrides
        self.confirmed = confirmed
        self.excluded = excluded
    }

    package func resolve(_ request: NamingRequest) async -> NamingDecision {
        NamingDecision(
            names: request.automaticNames.merging(overrides.filter { request.labels.contains($0.key) }) { _, new in new
            },
            confirmedByUser: confirmed,
            excluded: excluded.intersection(request.labels)
        )
    }
}
