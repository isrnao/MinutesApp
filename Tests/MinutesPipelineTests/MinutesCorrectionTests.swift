import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

@Suite struct MinutesCorrectionTests {
    private func temporaryFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        try Data(text.utf8).write(to: url)
        return url
    }

    @Test(arguments: ["\n", "\r\n"])
    func preservesOriginalAndChangesOneSelection(newline: String) async throws {
        let body = "\u{feff}# 🍎 反則もの\n\n店頭の反則ものを用意。".replacing("\n", with: newline)
        let suffix = "\n\n---\n\n## Full Transcript\n\n[00:00] A: 反則もの\n".replacing("\n", with: newline)
        let url = try temporaryFile(body + suffix)
        defer { try? FileManager.default.removeItem(at: url) }
        let original = try await MinutesCorrection.open(url)
        #expect(original.body == body)
        let range = (original.body as NSString).range(of: "反則もの", options: .backwards)
        let selection = try #require(original.selection(range))
        let request = original.suggestion(for: selection, term: "販促物")
        #expect(request.prompt.user.contains("店頭の【販促物】を用意"))
        #expect(!request.prompt.user.contains("[00:00]"))
        let corrected = try await original.replacing(selection, with: "販促物")
        #expect(try Data(contentsOf: url) == Data((body.replacing("店頭の反則もの", with: "店頭の販促物") + suffix).utf8))
        await #expect(throws: MinutesCorrection.Failure.invalid) {
            _ = try await corrected.replacing(selection, with: "別の表記")
        }
    }

    @Test func protectsOtherEdits() async throws {
        let url = try temporaryFile("案内\nトップ")
        defer { try? FileManager.default.removeItem(at: url) }
        let doc = try await MinutesCorrection.open(url)
        #expect(doc.selection(NSRange(location: 0, length: 0)) == nil)
        #expect(doc.selection(NSRange(location: 0, length: 4)) == nil)
        let selection = try #require(doc.selection(NSRange(location: 3, length: 3)))
        try Data("別の編集".utf8).write(to: url)
        await #expect(throws: MinutesCorrection.Failure.changed) {
            _ = try await doc.replacing(selection, with: "POP")
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "別の編集")
    }

    @Test func rejectsAmbiguousOriginal() async throws {
        let url = try temporaryFile("本文\n## Full Transcript\n例\n\n---\n\n## Full Transcript\n\n全文")
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: MinutesCorrection.Failure.invalid) {
            _ = try await MinutesCorrection.open(url)
        }
    }

    @Test func protectsExistingNotes() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = GlossaryStore(url: url)
        let manual = [GlossaryEntry(term: "POP", note: "ポップ。販促物")]
        let ok = try await store.save(manual, ifUnchangedFrom: [])
        #expect(ok)
        let overwritten = try await store.save([GlossaryEntry(term: "POP")], ifUnchangedFrom: [])
        #expect(!overwritten)
        #expect(try await store.load() == manual)
    }
}
