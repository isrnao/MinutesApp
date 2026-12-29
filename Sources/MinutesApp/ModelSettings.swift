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
    /// モデルがアプリに入っているか。入っていれば、取り込みの操作と案内を出さない。
    let isBundled = ModelPack.bundled != nil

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
        panel.message = "信頼できるモデル一式（Models フォルダ、または配布用ディスクイメージ）を選んでください。検証してアプリ専用の場所にコピーします。"
        panel.prompt = "取り込む"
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
                case .alreadyInstalled: message = "取り込み済みのモデルは変更していません。"
                case .noSpace: message = "コピー用の空き容量が足りません。"
                case .incomplete: message = "選んだフォルダに必要なモデルがそろっていません。Models フォルダを選んでください。"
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
    @State private var showingSteps = false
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
                LabeledContent {
                    HStack {
                        if state.working { ProgressView().controlSize(.small) }
                        if state.hasPack {
                            Button("検証") { state.verify() }.disabled(state.working)
                        } else {
                            Button("取り込む…") { state.choosePack(for: model) }.disabled(state.working)
                        }
                    }
                } label: {
                    Text("ローカルモデル")
                    Text(state.title)
                }
                if let message = state.message { SettingNote(message) }
                if let problem = state.problem { SettingProblem(problem) }
            } footer: {
                SettingNote(
                    state.isBundled
                        ? "モデルはアプリに入っています。取り込みやダウンロードは要りません。" : "モデルはこの Mac に保存し、自動ではダウンロードしません。")
            }
            Section {
                LabeledContent("使用するモデル") {
                    Button("処理の流れを見る…") { showingSteps = true }
                }
                if let licenses = Self.licenses {
                    LabeledContent("ライセンス") {
                        Button("Finder で表示") { NSWorkspace.shared.activateFileViewerSelecting([licenses]) }
                    }
                }
            }
        }
        .settingsPane()
        .onAppear { state.refresh() }
        .sheet(isPresented: $showingSteps) {
            WorkflowSheet(steps: PipelineConfiguration.standardSteps)
        }
    }
}

extension ModelSettings {
    /// 今の利用状態。
    fileprivate var title: String {
        switch work {
        case .importing: return "取り込み中"
        case .verifying: return "検証中"
        case nil: break
        }
        guard hasPack, let status else { return "未導入" }
        switch status.verification {
        case .unchecked: return isBundled ? "アプリに同梱" : "取り込み済み・未検証"
        case .incomplete: return "ファイルが不足しています（\(status.missing.count)項目）"
        case .invalid: return "検証に失敗しました"
        case .verified: return "検証済み"
        }
    }

    /// 同梱の部品の問題。取り込みでは直らないので、モデルの状態とは分けて出す。
    fileprivate var problem: String? {
        guard !working, let status else { return nil }
        var parts: [String] = []
        if !status.transcriberExecutable { parts.append("文字起こし") }
        if !status.helperExecutable { parts.append("議事録の作成") }
        if !status.templateReadable { parts.append("内蔵テンプレート") }
        return parts.isEmpty ? nil : "アプリに同梱の部品を利用できません（\(parts.joined(separator: "・"))）。アプリの構成を確認してください。"
    }
}
