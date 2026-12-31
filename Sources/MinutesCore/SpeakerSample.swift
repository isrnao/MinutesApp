import Foundation

/// 名前付けの画面で試聴する区間を選ぶ。
///
/// その話者の区間のうち、1.5 秒以上あり、前後 0.5 秒以内にほかの話者の区間が重ならないもの（ほかの声が混ざらないもの）の中で
/// いちばん長いものを選ぶ。そういう区間が無ければ、その話者のいちばん長い区間。
package enum SpeakerSample {
    package static let minimumDuration = 1.5
    package static let purityWindow = 0.5
    /// 長すぎる区間は、頭からこの長さだけ再生する（長い区間で待たされないようにする）。
    package static let maximumDuration = 20.0

    package static func select(label: String, turns: [Diarization.Turn]) -> Diarization.Turn? {
        let own = turns.filter { $0.speaker == label }
        guard !own.isEmpty else { return nil }
        let others = turns.filter { $0.speaker != label }
        let pure = own.filter { candidate in
            candidate.end - candidate.start >= minimumDuration
                && !others.contains {
                    $0.start < candidate.end + purityWindow && candidate.start - purityWindow < $0.end
                }
        }
        let chosen = (pure.isEmpty ? own : pure).max { ($0.end - $0.start) < ($1.end - $1.start) }
        guard var turn = chosen else { return nil }
        turn.end = min(turn.end, turn.start + maximumDuration)
        return turn
    }
}
