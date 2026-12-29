import AppKit
import MinutesRuntime
import SwiftUI

/// 読み込みと検証は表示に使うスレッドの外で行い、設定画面を閉じても作業を続ける。
/// 作業中に開き直しても、`work` があるあいだは次を始めない。
@Observable final class ModelSettings {
    enum Work { case importing, verifying }

    private(set) var status: StandaloneDiagnostics?
    private(set) var work: Work?
    var working: Bool { work != nil }
    private(set) var message: String?
    private(set) var hasPack = false

    func refresh() {
        guard !working else { return }
        hasPack = FileManager.default.fileExists(atPath: ModelPack.installed.root.path)
        let current = StandaloneDiagnostics.inspect(verify: false)
        // ペインを開き直しただけで、この起動中に確かめた結果を「未検証」に戻さない。
        if current.missing.isEmpty, let status, status.verification == .verified || status.verification == .invalid {
            return
        }
        status = current
    }

    func verify() {
        guard !working else { return }
        work = .verifying
        message = nil
        Task {
            status = await Task.detached(priority: .utility) { StandaloneDiagnostics.inspect(verify: true) }.value
            work = nil
        }
    }

    func choosePack(for model: AppModel) {
        guard !working else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "「Models」フォルダか配布用ディスクイメージを選択してください。信頼できる配布元のものだけを追加してください。"
        panel.prompt = "追加"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        work = .importing
        message = nil
        Task {
            defer {
                work = nil
                hasPack = FileManager.default.fileExists(atPath: ModelPack.installed.root.path)
            }
            do {
                try await Task.detached(priority: .utility) {
                    try StandaloneDiagnostics.install(from: url)
                }.value
                status = StandaloneDiagnostics.inspect(verify: false).afterSuccessfulImport()
                message = model.activateImportedPack()
            } catch let error as ModelPack.PackError {
                switch error {
                case .alreadyInstalled: message = "モデルは追加済みのため、変更していません。"
                case .noSpace: message = "コピー用の空き容量が足りません。"
                case .incomplete: message = "必要なモデルがそろっていません。「Models」フォルダを選択してください。"
                case .invalidFile, .incompatible: message = "ファイル形式やモデルの版を確認してください。"
                }
            } catch {
                message = "モデルを読み書きできませんでした。フォルダへのアクセスと空き容量を確認してください。"
            }
        }
    }
}

struct ModelSettingsPane: View {
    let model: AppModel
    private var state: ModelSettings { model.modelSettings }

    /// 第三者のソフトウェアとモデルの一覧。原文と一緒に、配布用に作ったアプリにだけ入る。
    private static let licenses: URL? = {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("Licenses/THIRD_PARTY_NOTICES.md"),
            FileManager.default.isReadableFile(atPath: url.path)
        else { return nil }
        return url
    }()

    var body: some View {
        Form {
            Section {
                LabeledContent("モデル") {
                    // 状態はボタンの左に出し、行の高さとボタンの位置を変えない。
                    HStack {
                        if state.working { ProgressView().controlSize(.small) }
                        if let status = state.statusText {
                            if state.needsAttention {
                                AttentionValue(status)
                            } else {
                                Text(status).foregroundStyle(.secondary).fixedSize()
                            }
                        }
                        if state.hasPack {
                            Button("モデルを検証") { state.verify() }.disabled(state.working)
                        } else {
                            Button("モデルを追加…") { state.choosePack(for: model) }.disabled(state.working)
                        }
                    }
                }
                if let message = state.message { SettingNote(message) }
                if let problem = state.problem { SettingProblem(problem) }
            }
            ModelListSection(steps: PipelineConfiguration.standardSteps)
            if let licenses = Self.licenses {
                Section {
                    NavigationRow("ライセンス", value: "Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([licenses])
                    }
                }
            }
        }
        .settingsPane()
        .onAppear { state.refresh() }
    }
}

extension ModelSettings {
    /// 作業中か、対応が必要か、検証を終えたときだけ出す。追加済みで問題が無ければ nil。
    fileprivate var statusText: String? {
        switch work {
        case .importing: return "追加中…"
        case .verifying: return "検証中…"
        case nil: break
        }
        guard hasPack, let status else { return "未追加" }
        switch status.verification {
        case .unchecked: return nil
        case .incomplete: return "ファイル不足（\(status.missing.count)項目）"
        case .invalid: return "検証に失敗しました"
        case .verified: return "検証済み"
        }
    }

    fileprivate var needsAttention: Bool {
        guard !working else { return false }
        guard hasPack, let status else { return true }
        return status.verification == .incomplete || status.verification == .invalid
    }

    /// 同梱の部品の問題。モデルを追加しても直らないので、モデルの状態とは分けて出す。
    fileprivate var problem: String? {
        guard !working, let status else { return nil }
        var parts: [String] = []
        if !status.transcriberExecutable { parts.append("文字起こし") }
        if !status.helperExecutable { parts.append("議事録の作成") }
        if !status.templateReadable { parts.append("標準テンプレート") }
        return parts.isEmpty ? nil : "アプリに必要なファイルを使用できません（\(parts.joined(separator: "・"))）。アプリを入れ直してください。"
    }
}
