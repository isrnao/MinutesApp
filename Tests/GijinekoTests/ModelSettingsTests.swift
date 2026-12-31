import Foundation
import MinutesRuntime
import Testing

@testable import Gijineko

/// 本物のモデルは使わない。空のファイルを置き、「そろっているが中身が違う」状態を作る。
@MainActor @Suite struct ModelSettingsTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var pack: ModelPack { ModelPack(root: root.appendingPathComponent("v3", isDirectory: true)) }

    private func placeEmptyFiles() throws {
        for item in pack.missing {
            let url = pack.root.appendingPathComponent(item)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
    }

    @Test func brokenPackExplainsHowToReplaceIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try placeEmptyFiles()
        let settings = ModelSettings(pack: pack, isBundled: false)
        settings.refresh()
        // 確かめる前は、何も出さない。
        #expect(settings.hasPack && settings.statusText == nil && settings.packProblem == nil)

        settings.verify()
        #expect(settings.statusText == "確認中…" && settings.packProblem == nil)
        try await waitUntil { !settings.working }
        #expect(settings.needsAttention && settings.statusText == "ファイルに問題があります")
        #expect(settings.packProblem?.contains("「v3」フォルダをゴミ箱に入れて") == true)
        #expect(settings.problem?.contains("モデル") != true)

        // 画面を開き直しただけでは、結果を消さない。
        settings.refresh()
        #expect(settings.packProblem != nil)

        // 片付けて戻ると、追加できる状態になる。
        try FileManager.default.removeItem(at: pack.root)
        settings.refresh()
        #expect(!settings.hasPack && settings.statusText == "未追加" && settings.packProblem == nil)
    }

    @Test func packWithMissingFilesIsReportedWithoutVerifying() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: pack.root, withIntermediateDirectories: true)
        let settings = ModelSettings(pack: pack, isBundled: false)
        settings.refresh()
        #expect(settings.statusText == "ファイル不足（\(pack.missing.count)項目）")
        #expect(settings.packProblem != nil)
    }

    /// 同梱している版では、フォルダの片付けではなく、アプリの入れ直しを案内する。
    @Test func bundledModelsAskToReinstallTheApp() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: pack.root, withIntermediateDirectories: true)
        let settings = ModelSettings(pack: pack, isBundled: true)
        settings.refresh()
        #expect(settings.packProblem == nil)
        let problem = try #require(settings.problem)
        #expect(problem.contains("（モデル") && problem.hasSuffix("アプリを入れ直してください。"))

        try placeEmptyFiles()
        settings.refresh()
        #expect(settings.problem?.contains("（モデル") != true)
    }
}
