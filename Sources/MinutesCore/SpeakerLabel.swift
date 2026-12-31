/// 名前の決まっていない話者の呼び名。画面・文字起こし・議事録に、このまま出る。
package enum SpeakerLabel {
    /// 話者を区別できないときの、マイク側の行の話者名（設定で変えられる）。
    package static let ownSide = "自分"
    /// 話者を区別できないときの、相手側の行の話者名。
    package static let otherSide = "相手側"
    /// 話者の区間が 1 つも無いときの話者名。
    package static let unidentified = "話者不明"

    /// 話者分離の番号（0 から）の呼び名。「話者1」から始める。
    package static func numbered(_ index: Int) -> String { "話者\(index + 1)" }

    /// 2 本の録音で、どちらの音声の話者かを表す前置き（「相手側の話者1」）。
    static let otherSidePrefix = "相手側の"
    static let ownSidePrefix = "マイク側の"

    /// 人の名前ではない呼び名か。前の版で作った文字起こしの呼び名も含む。
    static func isPlaceholder(_ label: String) -> Bool {
        label.wholeMatch(of: /(?:(?:相手側|マイク側)の)?話者\s?\d+|自分|相手側|話者不明/) != nil
            || label.wholeMatch(of: /(?:[RM]_)?SPEAKER[_ ]?\d+|Me|Remote|UNKNOWN/.ignoresCase()) != nil
    }

    // MARK: 前の版の呼び名

    /// 前の版が、相手側の行に付けた話者名。どちらの音声の行かを保存していなかった頃の行を見分けるのに使う。
    package static let formerOtherSide = "Remote"
    /// 前の版の、マイク側の話者名の既定値。
    package static let formerOwnSide = "Me"

    /// 前の版が付けた番号の呼び名（`R_SPEAKER_0` など）を、今の呼び名に直す。それ以外はそのまま返す。
    /// 名前の確認を待つ間にアプリを更新した会議と、コマンド版の引数に使う。
    package static func current(_ label: String) -> String {
        guard let match = label.wholeMatch(of: /(?:([RM])_)?SPEAKER_(\d{1,4})/), let index = Int(match.2) else {
            return label
        }
        let side: SpeakerKey.Side =
            switch match.1 {
            case "R": .remote
            case "M": .local
            default: .single
            }
        return SpeakerKey(side: side, id: numbered(index)).encoded
    }

    /// 呼び名をキーにした表を、今の呼び名に直す。
    static func current<Value>(_ table: [String: Value]) -> [String: Value] {
        Dictionary(table.map { (current($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
    }
}
