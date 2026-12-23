import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

@Suite struct GlossaryStoreTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "minutes-glossary-\(UUID().uuidString)")
    private var file: URL { root.appendingPathComponent("glossary.json") }

    @Test func savesAndLoadsForTheOwnerOnly() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = GlossaryStore(url: file)
        #expect(try await store.load().isEmpty)
        let entries = [GlossaryEntry(term: "POP", note: "ポップ。販促物"), GlossaryEntry(term: "規程")]
        try await store.save(entries)
        #expect(try await GlossaryStore(url: file).load() == entries)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test(arguments: ["壊れた内容", "{\"schemaVersion\": 2, \"entries\": []}"])
    func unreadableFileIsAnErrorNotAnEmptyList(content: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(content.utf8).write(to: file)
        await #expect(throws: StoreError.unreadableGlossary) {
            try await GlossaryStore(url: file).load()
        }
    }
}
