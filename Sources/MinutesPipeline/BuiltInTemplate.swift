import Foundation

/// 内蔵テンプレートと、アプリの中で編集した写し。
/// 署名済みのアプリに入っている原本は変えず、編集した内容だけをアプリのデータに置く。写しを消せば初期状態に戻る。
package struct BuiltInTemplate: Sendable {
    package enum Failure: Error, Equatable {
        case originalUnreadable
        /// 編集した写しがあるのに読めない。黙って原本に切り替えず、直すか初期状態に戻すまで止める。
        case editedUnreadable
        case selectedUnreadable
        case empty
        case notSaved
    }

    private let original: URL
    private let edited: URL

    package init(original: URL, edited: URL) {
        self.original = original
        self.edited = edited
    }

    package func originalText() throws(Failure) -> String {
        guard let text = Self.text(at: original) else { throw .originalUnreadable }
        return text
    }

    /// 編集した内容。編集していなければ nil。
    package func editedText() throws(Failure) -> String? {
        guard FileManager.default.fileExists(atPath: edited.path) else { return nil }
        guard let text = Self.text(at: edited) else { throw .editedUnreadable }
        return text
    }

    /// ジョブに保存する内容。選んだファイル（空なら内蔵）、編集した内蔵の順に使い、どちらも無ければ nil（原本）。
    package func jobText(selectedPath: String) throws(Failure) -> String? {
        guard !selectedPath.isEmpty else { return try editedText() }
        guard let text = Self.text(at: URL(fileURLWithPath: selectedPath)) else { throw .selectedUnreadable }
        return text
    }

    /// 原本と同じ内容なら写しを残さない（アプリの更新で原本が変わったときに、新しい方を使うため）。
    package func save(_ text: String) throws(Failure) {
        guard !Self.isBlank(text) else { throw .empty }
        if try text == originalText() {
            try reset()
            return
        }
        do { try SecureFile.write(Data(text.utf8), to: edited) } catch { throw .notSaved }
    }

    package func reset() throws(Failure) {
        guard FileManager.default.fileExists(atPath: edited.path) else { return }
        do { try FileManager.default.removeItem(at: edited) } catch { throw .notSaved }
    }

    /// UTF-8 で読めて、空でない文だけを返す。選んだファイルを確かめるときも同じ条件を使う。
    package static func text(at url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8), !isBlank(text) else { return nil }
        return text
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
