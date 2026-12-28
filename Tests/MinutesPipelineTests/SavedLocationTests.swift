import Foundation
import Testing

@testable import MinutesPipeline

@Suite struct SavedLocationTests {
    private let files = FileManager.default
    private let root: URL

    init() throws {
        // 一時フォルダはリンク越しの場所なので、ブックマークから戻る場所と比べられるよう、実際の場所に直す。
        let temporary = files.temporaryDirectory
        let path = try temporary.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath ?? temporary.path
        root = URL(fileURLWithPath: path, isDirectory: true)
            .appendingPathComponent("minutes-folder-\(UUID().uuidString)", isDirectory: true)
    }

    private func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try files.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func renamedFolderIsFollowed() throws {
        defer { try? files.removeItem(at: root) }
        let chosen = SavedLocation(choosing: try folder("ミーティング"))
        #expect(chosen.bookmark != nil)
        #expect(chosen.opened() == chosen)
        let moved = root.appendingPathComponent("移動先", isDirectory: true)
        try files.moveItem(at: chosen.url, to: moved)
        let opened = chosen.opened()
        #expect(opened.url.path == moved.path)
        // 権利も今の場所のものに作り直す。
        #expect(opened.bookmark != nil && opened.bookmark != chosen.bookmark)
        #expect(opened.opened() == opened)
    }

    @Test func missingFolderKeepsItsBookmarkUntilItReturns() throws {
        defer { try? files.removeItem(at: root) }
        let chosen = SavedLocation(choosing: try folder("外付け"))
        try files.removeItem(at: chosen.url)
        #expect(chosen.opened() == chosen)
        _ = try folder("外付け")
        #expect(chosen.opened().url.path == chosen.url.path)
        #expect(SavedLocation(choosing: root.appendingPathComponent("無い")).bookmark == nil)
    }

    @Test func trashedFolderIsNotFollowed() throws {
        defer { try? files.removeItem(at: root) }
        let chosen = SavedLocation(choosing: try folder("trash-\(UUID().uuidString)"))
        var trashed: NSURL?
        try files.trashItem(at: chosen.url, resultingItemURL: &trashed)
        // ゴミ箱に残すのは、このテストが作った空のフォルダだけなので、消して戻す。
        defer { if let trashed = trashed as URL? { try? files.removeItem(at: trashed) } }
        #expect(chosen.opened() == chosen)
    }

    /// エディタは保存のたびにファイルを差し替える。そのたびに権利を作り直していれば、後の改名も追える。
    @Test func fileReplacedByAnEditorIsStillFollowedAfterRename() throws {
        defer { try? files.removeItem(at: root) }
        let file = try folder("テンプレート").appendingPathComponent("週次.md")
        try Data("1".utf8).write(to: file)
        let chosen = SavedLocation(choosing: file)
        try Data("2".utf8).write(to: file, options: .atomic)
        let edited = chosen.opened()
        #expect(edited.url == file)
        #expect(edited.bookmark != nil && edited.bookmark != chosen.bookmark)
        let moved = root.appendingPathComponent("定例.md")
        try files.moveItem(at: file, to: moved)
        let opened = edited.opened()
        #expect(opened.url == moved)
        #expect(BuiltInTemplate.text(at: opened.url) == "2")
    }

    /// リンク越しに選んだ場所をリンク先に書き換えると、リンクを張り替えても前のファイルを使い続けてしまう。
    @Test func linkIsKeptSoThatItsNewTargetIsUsed() throws {
        defer { try? files.removeItem(at: root) }
        let folder = try folder("リンク")
        let link = folder.appendingPathComponent("今.md")
        for name in ["v1", "v2"] { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        try files.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("v1"))
        let opened = SavedLocation(choosing: link).opened()
        #expect(opened.url == link)
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("v2"))
        #expect(BuiltInTemplate.text(at: opened.opened().url) == "v2")
    }

    @Test func clearedSettingMeansNothingIsChosen() throws {
        let suite = "minutes-folder-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // 前の版は、選んでいないことを空の文字列で残す。
        defaults.set("", forKey: "file")
        #expect(SavedLocation(defaults: defaults, key: "file", isDirectory: false) == nil)
        SavedLocation(url: root, bookmark: Data([1])).save(in: defaults, key: "file")
        SavedLocation.remove(from: defaults, key: "file")
        #expect(defaults.object(forKey: "file") == nil && defaults.object(forKey: "fileBookmark") == nil)
    }

    @Test func settingsKeepThePathForOlderVersionsAndIgnoreItsStaleBookmark() throws {
        let suite = "minutes-folder-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? files.removeItem(at: root)
        }
        #expect(SavedLocation(defaults: defaults, key: "folder", isDirectory: true) == nil)
        let first = SavedLocation(choosing: try folder("first"))
        first.save(in: defaults, key: "folder")
        #expect(defaults.string(forKey: "folder") == first.url.path)
        #expect(SavedLocation(defaults: defaults, key: "folder", isDirectory: true) == first)

        // 前の版は場所だけを書き換える。前のフォルダの権利を使うと、違う場所に保存してしまう。
        let second = try folder("second")
        defaults.set(second.path, forKey: "folder")
        let changed = try #require(SavedLocation(defaults: defaults, key: "folder", isDirectory: true))
        #expect(changed.url.path == second.path)
        #expect(changed.bookmark == nil)
        #expect(changed.opened() == changed)
    }

    @Test func jobSettingsSavedBeforeBookmarksStillDecode() throws {
        let settings = JobSettings(
            output: SavedLocation(url: root, bookmark: Data([1])), micLabel: "自分", options: .init(), customTemplate: nil
        )
        let encoded = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(JobSettings.self, from: encoded) == settings)
        var old = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(old.removeValue(forKey: "outputBookmark") != nil)
        let decoded = try JSONDecoder().decode(JobSettings.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.outputBookmark == nil)
        #expect(decoded.output.opened().url.path == root.path)
    }
}
