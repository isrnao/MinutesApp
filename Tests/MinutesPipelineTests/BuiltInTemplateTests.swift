import Foundation
import Testing

@testable import MinutesPipeline

@Suite struct BuiltInTemplateTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "minutes-template-\(UUID().uuidString)")
    private var original: URL { root.appendingPathComponent("original.md") }
    private var edited: URL { root.appendingPathComponent("data/template.md") }
    private var store: BuiltInTemplate { BuiltInTemplate(original: original, edited: edited) }

    private func writeOriginal(_ text: String = "原本\n") throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: original)
    }

    @Test func savesACopyAndLeavesTheOriginal() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOriginal()
        #expect(try store.editedText() == nil)
        try store.save("編集\n---\n")
        #expect(try store.editedText() == "編集\n---\n")
        #expect(try store.originalText() == "原本\n")
        let mode = try FileManager.default.attributesOfItem(atPath: edited.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func resetAndSavingTheOriginalTextBothRemoveTheCopy() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOriginal()
        try store.reset()
        try store.save("編集")
        try store.reset()
        #expect(try store.editedText() == nil)
        try store.save("編集")
        try store.save("原本\n")
        #expect(!FileManager.default.fileExists(atPath: edited.path))
        // 編集していなければ、アプリの更新で変わった原本を使う。
        try writeOriginal("新しい原本")
        #expect(try store.originalText() == "新しい原本")
    }

    @Test func emptyTextIsNotSaved() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOriginal()
        try store.save("編集")
        #expect(throws: BuiltInTemplate.Failure.empty) { try store.save(" \n") }
        #expect(try store.editedText() == "編集")
    }

    /// 読めない写しは黙って原本に切り替えない。初期状態に戻せば直る。
    @Test func unreadableCopyIsReportedAndCanBeReset() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOriginal()
        try store.save("編集")
        try Data([0xFF, 0xFE, 0x80]).write(to: edited)
        #expect(throws: BuiltInTemplate.Failure.editedUnreadable) { try store.editedText() }
        try store.reset()
        #expect(try store.editedText() == nil)
    }

    /// 選んだファイルを優先し、編集した内蔵は残す。読めないときに別のテンプレートへ黙って替えない。
    @Test func jobUsesTheSelectedFileThenTheEditedCopy() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOriginal()
        #expect(try store.jobText(selectedPath: "") == nil)
        try store.save("編集")
        #expect(try store.jobText(selectedPath: "") == "編集")
        let selected = root.appendingPathComponent("selected.md")
        try Data("選んだファイル".utf8).write(to: selected)
        #expect(try store.jobText(selectedPath: selected.path) == "選んだファイル")
        #expect(try store.editedText() == "編集")
        try Data().write(to: selected)
        #expect(throws: BuiltInTemplate.Failure.selectedUnreadable) {
            try store.jobText(selectedPath: selected.path)
        }
    }
}
