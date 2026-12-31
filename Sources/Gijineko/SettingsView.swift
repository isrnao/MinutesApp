import AppKit
import MinutesCore
import MinutesPipeline
import ServiceManagement
import SwiftUI

/// 設定ウインドウ。次回以降に効くものだけを置く（今の会議の操作はメニューと話者の確認で行う）。
struct SettingsView: View {
    let model: AppModel
    @Bindable var settings: AppSettings

    var body: some View {
        TabView(selection: $settings.pane) {
            GeneralSettingsPane(model: model, settings: settings)
                .tabItem { Label("一般", systemImage: "gearshape") }
                .tag(SettingsPane.general)
            RecordingSettingsPane(model: model, settings: settings)
                .tabItem { Label("録音", systemImage: "waveform") }
                .tag(SettingsPane.recording)
            MinutesSettingsPane(model: model, settings: settings)
                .tabItem { Label("議事録", systemImage: "doc.text") }
                .tag(SettingsPane.minutes)
            ModelSettingsPane(model: model)
                .tabItem { Label("モデル", systemImage: "cpu") }
                .tag(SettingsPane.models)
        }
        .frame(width: 520)
        .background(NoInitialFocus())
    }
}

extension View {
    /// ペインの中身に合わせた高さにする。グループ化したフォームは、そのままでは高さが決まらない。
    func settingsPane() -> some View {
        formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - 一般

private struct GeneralSettingsPane: View {
    let model: AppModel
    let settings: AppSettings
    @Environment(\.openURL) private var openURL
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var launchProblem: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("保存先") {
                    HStack {
                        if let folder = settings.outputFolder {
                            Label(folder.lastPathComponent, systemImage: "folder")
                                .lineLimit(1).truncationMode(.middle)
                                .help(folder.path)
                        } else {
                            AttentionValue("未設定")
                        }
                        Button(settings.outputFolder == nil ? "選択…" : "変更…") { chooseOutputFolder() }
                    }
                }
                if settings.outputFolder != nil, model.problems.contains(.outputFolderUnusable) {
                    SettingProblem("このフォルダは使用できません。別のフォルダを選択してください。")
                }
                if !model.modelSettings.hasPack {
                    NavigationRow("モデル", value: "未追加", needsAttention: true) { settings.pane = .models }
                }
            }
            Section("アクセス許可") {
                AccessRow(
                    title: "マイク", source: "自分の声", isDenied: model.microphonePermission == .denied,
                    button: model.microphonePermission == .undecided ? "アクセスを許可…" : "システム設定を開く…",
                    action: model.requestMicrophonePermission)
                // 許可の状態を録音の前に確かめる方法が macOS に無いので、足りなくてもここには印を出せない。
                AccessRow(
                    title: "システムオーディオ録音", source: "相手の声", isDenied: false, button: "システム設定を開く…",
                    action: model.openSystemAudioSettings
                )
                .help("はじめて録音するときに、macOS が許可を確認します")
            }
            Section {
                Toggle("ログイン時に起動", isOn: launchBinding)
                if let launchProblem {
                    SettingProblem(launchProblem, button: "システム設定を開く…") {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                }
            }
            Section("プライバシーとサポート") {
                LabeledContent("音声と議事録の処理", value: "このMac内のみ")
                if let page = GuidePage.privacy {
                    NavigationRow("プライバシーポリシー", value: "ブラウザ") { openURL(page) }
                }
                if let page = GuidePage.support {
                    NavigationRow("使い方とお問い合わせ", value: "ブラウザ") { openURL(page) }
                }
            }
        }
        .settingsPane()
        .onAppear {
            model.checkPermissions()
            model.modelSettings.refresh()
            refreshLaunchAtLogin()
        }
        // システム設定で許可して戻ったときに、表示を合わせる。
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLaunchAtLogin()
        }
    }

    private func refreshLaunchAtLogin() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
        if launchAtLogin { launchProblem = nil }
    }

    private func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "議事録・文字起こし・録音の保存先"
        panel.prompt = "選択"
        if panel.runModal() == .OK, let url = panel.url {
            settings.chooseOutputFolder(url)
            model.configurePipeline()
        }
    }

    /// 登録は、ユーザーがこの切り替えを押したときだけ変える（表示しただけでは変えない）。
    private var launchBinding: Binding<Bool> {
        Binding(
            get: { launchAtLogin },
            set: { enabled in
                do {
                    if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    launchProblem = nil
                } catch {
                    launchProblem = "変更できませんでした。「ログイン項目」を確認してください。"
                }
                let status = SMAppService.mainApp.status
                if status == .requiresApproval {
                    launchProblem = "「ログイン項目」で許可すると有効になります。"
                }
                launchAtLogin = status == .enabled
            })
    }
}

/// 案内のページ。Info.plist に書いてあるときだけ出す（Mac App Store 版。審査ガイドライン 5.1.1）。
private enum GuidePage {
    static let privacy = page("MinutesPrivacyPolicyURL")
    static let support = page("MinutesSupportURL")

    private static func page(_ key: String) -> URL? {
        (Bundle.main.object(forInfoDictionaryKey: key) as? String).flatMap(URL.init(string:))
    }
}

/// 録音の許可。許可済みの印は付けず、足りないときだけ知らせる。
private struct AccessRow: View {
    let title: String
    let source: String
    let isDenied: Bool
    let button: String
    let action: () -> Void

    var body: some View {
        LabeledContent {
            HStack {
                if isDenied { AttentionValue("許可されていません") }
                Button(button, action: action)
            }
        } label: {
            Text(title)
            Text(source)
        }
    }
}

// MARK: - 録音

private struct RecordingSettingsPane: View {
    let model: AppModel
    @Bindable var settings: AppSettings

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.autoRecord) {
                    Text("起動時に自動録音を開始")
                    Text("マイクと音声を同時に使うアプリを録音します")
                }
                if model.notifier.isDenied {
                    LabeledContent {
                        HStack {
                            AttentionValue("許可されていません")
                            Button("システム設定を開く…") { model.openNotificationSettings() }
                        }
                    } label: {
                        Text("通知")
                        Text("録音の開始と議事録の完成")
                    }
                }
            } footer: {
                SettingNote("録音は相手に通知されません。参加者の同意を得てください。")
            }
            Section {
                Toggle(isOn: $settings.includeMicrophone) {
                    Text("マイク音声を議事録に含める")
                    Text("オフでも、マイクの録音は残ります")
                }
                TextField(text: $settings.micLabel, prompt: Text(SpeakerLabel.ownSide)) {
                    Text("マイクの話者名")
                    Text("話者を判別できないときに使用")
                }
                .disabled(!settings.includeMicrophone)
            } footer: {
                SettingNote("処理中の会議には適用されません。")
            }
        }
        .settingsPane()
    }
}

// MARK: - 議事録

private struct MinutesSettingsPane: View {
    private enum TemplateChoice: Hashable { case standard, file, other }

    let model: AppModel
    @Bindable var settings: AppSettings
    @Environment(\.openWindow) private var openWindow
    @State private var managingSpeakers = false
    @State private var names: [String] = []
    @State private var template: TemplateChoice = .standard
    @State private var templateProblem: String?

    var body: some View {
        Form {
            Section {
                Picker("テンプレート", selection: $template) {
                    Text("標準").tag(TemplateChoice.standard)
                    if !settings.templatePath.isEmpty {
                        Text(URL(fileURLWithPath: settings.templatePath).lastPathComponent).tag(TemplateChoice.file)
                    }
                    Divider()
                    Text("ファイルを選択…").tag(TemplateChoice.other)
                }
                .help(settings.templatePath)
                if let templateProblem { SettingProblem(templateProblem) }
                NavigationRow("標準テンプレートを編集", value: model.templateEditor.customized ? "編集済み" : nil) {
                    open("template")
                }
                if settings.templatePath.isEmpty, let problem = model.templateEditor.problem { SettingProblem(problem) }
            } footer: {
                SettingNote("処理中の会議には適用されません。")
            }
            Section("用語と話者") {
                NavigationRow("用語集") { open("glossary") }
                NavigationRow("登録済みの話者") { managingSpeakers = true }
                Picker(selection: $settings.ownName) {
                    Text("未設定").tag("")
                    ForEach(ownNameChoices, id: \.self) { Text($0).tag($0) }
                } label: {
                    Text("自分の名前")
                    Text("マイクに入ったほかの人の声を、除外の候補にします")
                }
            }
            Section {
                Picker("議事録を開くアプリ", selection: $settings.openMinutesExternally) {
                    Text(AppIdentity.displayName).tag(false)
                    Text("既定のアプリ").tag(true)
                }
            }
        }
        .settingsPane()
        .task { await loadNames() }
        .onAppear {
            checkTemplate()
            model.templateEditor.load()
        }
        .onChange(of: template) { _, choice in
            // 選択画面を、表示の更新の途中で開かない。
            Task { apply(choice) }
        }
        .onChange(of: managingSpeakers) { _, open in
            // 管理の画面で足した名前や変えた名前を、選択肢に出す。
            if !open { Task { await loadNames() } }
        }
        .sheet(isPresented: $managingSpeakers) {
            SpeakerSettingsView(store: model.speakers, settings: settings)
        }
    }

    private var currentTemplate: TemplateChoice { settings.templatePath.isEmpty ? .standard : .file }

    /// 前の版では登録していない名前も入力できたので、今の値は一覧に無くても残す。
    private var ownNameChoices: [String] {
        settings.ownName.isEmpty || names.contains(settings.ownName) ? names : [settings.ownName] + names
    }

    private func open(_ id: String) {
        openWindow(id: id)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func loadNames() async {
        names = (try? await model.speakers.load())?.selectableNames ?? []
    }

    private func apply(_ choice: TemplateChoice) {
        switch choice {
        case .file: return
        case .standard:
            guard !settings.templatePath.isEmpty else { return }
            settings.chooseTemplate(nil)
            templateProblem = nil
        case .other:
            chooseTemplate()
            // 選ばずに閉じたら、元の選択に戻す。
            template = currentTemplate
        }
    }

    private func chooseTemplate() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "議事録のテンプレート（UTF-8 のテキスト）"
        panel.prompt = "選択"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard Self.isReadable(url.path) else {
            templateProblem = "ファイルを読めないため、変更していません。UTF-8 のテキストを選択してください。"
            return
        }
        settings.chooseTemplate(url)
        templateProblem = nil
    }

    private func checkTemplate() {
        // 開いている間に移動や改名をしていたら、今の場所を出す。
        settings.updateTemplate(settings.template, to: settings.template?.opened())
        template = currentTemplate
        templateProblem =
            settings.templatePath.isEmpty || Self.isReadable(settings.templatePath)
            ? nil : "テンプレートを読めません。別のテンプレートを選択してください。保管済みの録音は、次に起動したときに処理します。"
    }

    /// 議事録を作るときと同じ条件で確かめる（`AppModel.enqueue`）。
    private static func isReadable(_ path: String) -> Bool {
        BuiltInTemplate.text(at: URL(fileURLWithPath: path)) != nil
    }
}
