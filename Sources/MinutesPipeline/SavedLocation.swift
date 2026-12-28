import Foundation
import os

/// 利用者が選んだフォルダかファイル。場所と、アプリを開き直した後も使うための権利（ブックマーク）を対で持つ。
/// サンドボックスの中では、場所だけを覚えても、次の起動からは読み書きできない。
package struct SavedLocation: Sendable, Equatable {
    package var url: URL
    package var bookmark: Data?

    package init(url: URL, bookmark: Data?) {
        self.url = url
        self.bookmark = bookmark
    }

    /// 選んだばかりか、場所だけを覚えていたもの。権利を作れなければ（もう無いなど）場所だけを持つ。
    package init(choosing url: URL) {
        self.init(url: url, bookmark: Self.makeBookmark(url))
    }

    /// 使い始める。移動や改名をしていたら、今の場所に直して返す。
    /// 見つからないときは、そのまま返す（外付けディスクを外している間に、権利を失わないため）。
    /// エディタの保存でファイルが差し替わると権利が古くなるので、返した値を保存し直す。
    package func opened() -> SavedLocation {
        guard let bookmark else { return self }
        var stale = false
        guard
            let found = try? URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                relativeTo: nil, bookmarkDataIsStale: &stale),
            !Self.isInTrash(found)
        else { return self }
        Self.startAccess(found)
        let renewed = stale ? Self.makeBookmark(found) ?? bookmark : bookmark
        // ブックマークはリンクの先を指す。元の場所のまま使えるなら変えない（リンクを張り替えたときに追えるように）。
        if FileManager.default.isReadableFile(atPath: url.path) { return SavedLocation(url: url, bookmark: renewed) }
        // 権利の付いた URL を保存すると余計な情報が付きうるので、場所だけの URL に直す。
        let moved = URL(fileURLWithPath: found.path, isDirectory: url.hasDirectoryPath)
        return SavedLocation(url: moved, bookmark: renewed)
    }

    /// フォルダに保存できるか。サンドボックスの外では、無いフォルダも保存のときに作るので、いつも true。
    package var isUsable: Bool {
        !Self.sandboxed || FileManager.default.isWritableFile(atPath: url.path)
    }

    private static let sandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    private static func makeBookmark(_ url: URL) -> Data? {
        try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// ブックマークは、ゴミ箱へ移したものも追う。捨てたフォルダに会議を保存せず、捨てたテンプレートも使わない。
    private static func isInTrash(_ url: URL) -> Bool {
        var relationship = FileManager.URLRelationship.other
        try? FileManager.default.getRelationship(
            &relationship, of: .trashDirectory, in: .userDomainMask, toItemAt: url)
        return relationship != .other
    }

    /// 使い始めた場所。処理のほか、結果を開くときや選択画面でも要るので、アプリが終わるまで止めない。
    /// 止めない代わりに、同じ場所は 1 回だけ始める。
    private static let accessed = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    private static func startAccess(_ url: URL) {
        accessed.withLock { paths in
            guard !paths.contains(url.path), url.startAccessingSecurityScopedResource() else { return }
            paths.insert(url.path)
        }
    }
}

// MARK: - 設定への保存

extension SavedLocation {
    /// 場所は、前の版も読めるよう、これまでと同じ文字列で残す。
    /// 権利は場所と組にして別に残し、前の版が場所だけを書き換えたときは使わない。
    /// 空の文字列は、前の版が「選んでいない」として残した値。
    package init?(defaults: UserDefaults, key: String, isDirectory: Bool) {
        guard let path = defaults.string(forKey: key), !path.isEmpty else { return nil }
        let bookmarks = defaults.dictionary(forKey: Self.bookmarkKey(key)) as? [String: Data]
        self.init(url: URL(fileURLWithPath: path, isDirectory: isDirectory), bookmark: bookmarks?[path])
    }

    package func save(in defaults: UserDefaults, key: String) {
        defaults.set(url.path, forKey: key)
        defaults.set(bookmark.map { [url.path: $0] }, forKey: Self.bookmarkKey(key))
    }

    package static func remove(from defaults: UserDefaults, key: String) {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: bookmarkKey(key))
    }

    private static func bookmarkKey(_ key: String) -> String { key + "Bookmark" }
}
