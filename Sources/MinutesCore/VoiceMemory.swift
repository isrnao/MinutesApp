import Foundation

/// 名前付けで確定した名前と声を、覚えている声に加える。
package enum VoiceMemory {
    package struct Outcome: Sendable, Equatable {
        package var speakers: [KnownVoice]
        /// 声を覚えた名前（並べたもの）。
        package var learned: [String]
        /// 声が壊れていて（NaN・Inf）覚えられなかった名前。ほかのラベルで覚えられた名前は含まない。
        package var unusableVoice: [String]
    }

    /// - Parameters:
    ///   - mapping: ラベルから確定した名前へ。名前がラベルと同じ（名前を付けなかった）ものは覚えない。
    ///   - embeddings: ラベルごとの声。
    ///   - speakingTimes: ラベルごとの話した時間（秒）。
    ///   - excludedLabels: 覚えないラベル。回り込みのある会議のマイク側を入れる。
    package static func update(
        _ stored: [KnownVoice],
        mapping: [String: String],
        embeddings: [String: [Float]],
        speakingTimes: [String: Double],
        excludedLabels: Set<String> = [],
        now: Date
    ) -> Outcome {
        var speakers = stored
        var positions = Dictionary(speakers.enumerated().map { ($1.name, $0) }, uniquingKeysWith: min)
        var learned: Set<String> = []
        var broken: Set<String> = []
        // 同じ人に 2 つのラベルが付くことがある。辞書の順に左右されないよう、ラベルの順に加える。
        for label in embeddings.keys.sorted() where !excludedLabels.contains(label) {
            guard let name = mapping[label], name != label, let voice = embeddings[label] else { continue }
            // 更新前に名前の確認待ちになった会議の声で、新しい登録を上書きしない。
            guard voice.count != KnownVoice.retiredDimension else { continue }
            guard voice.allSatisfy(\.isFinite) else {
                broken.insert(name)
                continue
            }
            let position = positions[name] ?? speakers.count
            if position == speakers.count {
                speakers.append(KnownVoice(name: name))
                positions[name] = position
            }
            speakers[position].remember(voice, seconds: speakingTimes[label] ?? 0, at: now)
            learned.insert(name)
        }
        return Outcome(
            speakers: speakers, learned: learned.sorted(), unusableVoice: broken.subtracting(learned).sorted())
    }
}
