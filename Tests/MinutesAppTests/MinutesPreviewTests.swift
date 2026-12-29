import AppKit
import MinutesPipeline
import Testing

@testable import MinutesApp

@MainActor
@Suite struct MinutesPreviewTests {
    @Test func previewIsDefaultAndExternalOpeningPersists() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        #expect(!settings.openMinutesExternally)
        settings.openMinutesExternally = true
        let reopened = AppSettings(defaults: defaults)
        #expect(reopened.openMinutesExternally)
        reopened.openMinutesExternally = false
        #expect(!AppSettings(defaults: defaults).openMinutesExternally)
    }

    @Test func rendersMinutesAndPreservesTranscript() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let transcript = "[00:00] A: **そのまま**\n[00:05] B: 了解です。"
        let url = try OutputFolder(root: folder).saveMinutes(
            """
            # 定例会
            **日付:** 12月1日
            **時刻:** 10時

            ## 決定事項
            - **来週**公開
            - 次回は金曜日

            ## タスク
            | タスク | 担当 | 期限 |
            | --- | --- | --- |
            | 確認 |   | 明日 |
            | 共有 | B |  |
            """, transcript: transcript, name: "架空")
        let loaded = await MinutesPreview.read(url)
        let rendered = try #require(loaded).render()
        #expect(rendered.string.hasPrefix("定例会\n日付: 12月1日\n時刻: 10時"))
        #expect(rendered.string.contains("•  来週公開\n•  次回は金曜日"))
        #expect(rendered.string.contains("確認\n\n明日\n共有\nB\n\n"))
        #expect(rendered.string.hasSuffix(transcript))
        let title = try #require(rendered.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let deadline = (rendered.string as NSString).range(of: "明日").location
        try #require(deadline != NSNotFound)
        let font = try #require(rendered.attribute(.font, at: deadline, effectiveRange: nil) as? NSFont)
        #expect(title.pointSize > font.pointSize)
        let style = try #require(
            rendered.attribute(.paragraphStyle, at: deadline, effectiveRange: nil) as? NSParagraphStyle)
        let cell = try #require(style.textBlocks.first as? NSTextTableBlock)
        #expect(cell.startingRow == 1)
        #expect(cell.startingColumn == 2)
    }

    @Test func externalContentStaysText() {
        let preview = MinutesPreview("[資料](https://example.invalid) ![図](https://example.invalid/a.png)").render()
        #expect(preview.string.contains("資料"))
        #expect(preview.attribute(.link, at: 0, effectiveRange: nil) == nil)
        #expect(!preview.containsAttachments)
    }
}
