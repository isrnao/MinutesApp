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
            RecordingSettingsPane(settings: settings)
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

/// 説明の行。長い日本語も省略せずに折り返す。
struct SettingNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// すぐに直せる問題の行。色だけに頼らず、印を添える。
struct SettingProblem: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 一般

private struct GeneralSettingsPane: View {
    let model: AppModel
    let settings: AppSettings
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var relaunchFailed = false
    @State private var launchProblem: String?

    var body: some View {
        Form {
            Section {
                if settings.outputFolder == nil {
                    SettingProblem("はじめに、議事録と録音の保存先を選んでください。")
                } else if model.problems.contains(.outputFolderUnusable) {
                    SettingProblem("保存先を使えません。フォルダを選び直してください。")
                }
                LabeledContent("保存先") {
                    HStack {
                        Text(settings.outputFolder?.lastPathComponent ?? "未設定")
                            .lineLimit(1).truncationMode(.middle)
                            .help(settings.outputFolder?.path ?? "")
                        Button("選ぶ…") { chooseOutputFolder() }
                    }
                }
                if !model.modelSettings.hasPack {
                    LabeledContent("モデル") {
                        HStack {
                            Text("未導入")
                            Button("モデルを設定…") { settings.pane = .models }
                        }
                    }
                }
            }
            Section("録音に必要な許可") {
                PermissionRow(
                    title: "マイク", note: "自分の声を録るために使います。", state: model.microphonePermission,
                    request: model.requestMicrophonePermission)
                PermissionRow(
                    title: "画面収録", note: "会議アプリの音声を録るために使います。", state: model.screenRecordingPermission,
                    request: model.requestScreenRecordingPermission)
                if let hint = model.relaunchHint {
                    LabeledContent {
                        Button("開き直す") { relaunchFailed = !model.relaunch() }
                            .disabled(!model.canRelaunch)
                    } label: {
                        Text(hint)
                        if !model.canRelaunch { Text("録音や処理が終わると押せます。") }
                    }
                    if relaunchFailed { SettingProblem("開き直せませんでした。メニューの「終了」で終えてから、開いてください。") }
                }
            }
            Section {
                Toggle("ログイン時に起動", isOn: launchBinding)
                if let launchProblem { SettingProblem(launchProblem) }
            } footer: {
                SettingNote("音声・文字起こし・議事録は、この Mac の中だけで処理します。")
            }
        }
        .settingsPane()
        .onAppear {
            model.checkPermissions()
            model.modelSettings.refresh()
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "議事録・文字起こし・録音を保存するフォルダを選んでください。"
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
                    launchProblem = "ログイン項目を変更できませんでした。システム設定の「ログイン項目」を確認してください。"
                }
                let status = SMAppService.mainApp.status
                if status == .requiresApproval {
                    launchProblem = "システム設定の「ログイン項目」で許可すると有効になります。"
                }
                launchAtLogin = status == .enabled
            })
    }
}

private struct PermissionRow: View {
    let title: String
    let note: String
    let state: AppModel.PermissionState
    let request: () -> Void

    var body: some View {
        LabeledContent {
            switch state {
            case .granted:
                Label("許可済み", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            case .undecided:
                Button("許可する…", action: request)
            case .denied:
                HStack {
                    Label("未許可", systemImage: "exclamationmark.triangle")
                    Button("システム設定を開く…", action: request)
                }
            }
        } label: {
            Text(title)
            Text(note)
        }
    }
}

// MARK: - 録音

private struct RecordingSettingsPane: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.autoRecord) {
                    Text("起動時に自動録音を有効にする")
                    Text("録音の開始は、相手に通知されません。")
                }
                LabeledContent("対象アプリ") {
                    HStack(spacing: 14) {
                        ForEach(MeetingApp.allCases, id: \.self) { app in
                            Toggle(app.shortName, isOn: watchBinding(app)).toggleStyle(.checkbox)
                        }
                    }
                }
                if settings.watchedApps.isEmpty { SettingProblem("自動録音を使うには、対象アプリを1つ以上選んでください。") }
            } footer: {
                SettingNote("対象アプリの変更は、次に自動録音を開始するときに反映します。")
            }
            Section {
                Toggle(isOn: $settings.includeMicrophone) {
                    Text("マイク音声を議事録に含める")
                    Text("オフでも、マイクの録音は残ります。")
                }
                TextField(text: $settings.micLabel) {
                    Text("マイクの表示名")
                    Text("下書きと、マイク側の話者を分けられないときに使います。")
                }
                .disabled(!settings.includeMicrophone)
            } footer: {
                SettingNote("これから録音を終える会議に反映します。処理中の会議は変わりません。")
            }
        }
        .settingsPane()
    }

    private func watchBinding(_ app: MeetingApp) -> Binding<Bool> {
        Binding(
            get: { settings.watchedApps.contains(app) },
            set: { on in
                if on { settings.watchedApps.insert(app) } else { settings.watchedApps.remove(app) }
            })
    }
}

// MARK: - 議事録

private struct MinutesSettingsPane: View {
    let model: AppModel
    @Bindable var settings: AppSettings
    @Environment(\.openWindow) private var openWindow
    @State private var managingSpeakers = false
    @State private var names: [String] = []
    @State private var templateProblem: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("テンプレート") {
                    HStack {
                        Text(templateName).lineLimit(1).truncationMode(.middle).help(settings.templatePath)
                        if !settings.templatePath.isEmpty {
                            Button("内蔵を使う") {
                                settings.chooseTemplate(nil)
                                templateProblem = nil
                            }
                        }
                        Button("ファイルを選ぶ…") { chooseTemplate() }
                    }
                }
                if let templateProblem { SettingProblem(templateProblem) }
                LabeledContent {
                    Button("編集…") {
                        openWindow(id: "template")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                } label: {
                    Text("内蔵テンプレート")
                    Text(model.templateEditor.customized ? "編集済み。編集画面で初期状態に戻せます。" : "初期状態")
                }
                if settings.templatePath.isEmpty, let problem = model.templateEditor.problem { SettingProblem(problem) }
                LabeledContent {
                    Button("用語集を開く…") {
                        openWindow(id: "glossary")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                } label: {
                    Text("用語集")
                    Text("議事録の表記を直します。文字起こしの原文は残ります。")
                }
            } footer: {
                SettingNote("テンプレートの変更は、これから録音を終える会議に反映します。")
            }
            Section("話者") {
                LabeledContent("登録した話者") {
                    Button("話者を管理…") { managingSpeakers = true }
                }
                Picker(selection: $settings.ownName) {
                    Text("未設定").tag("")
                    ForEach(ownNameChoices, id: \.self) { Text($0).tag($0) }
                } label: {
                    Text("自分の登録名")
                    Text("設定すると、マイクに入った周囲の人の声を、話者の確認で除外の候補にします。")
                }
            }
        }
        .settingsPane()
        .task { await loadNames() }
        .onAppear {
            checkTemplate()
            model.templateEditor.load()
        }
        .onChange(of: managingSpeakers) { _, open in
            // 管理の画面で足した名前や変えた名前を、選択肢に出す。
            if !open { Task { await loadNames() } }
        }
        .sheet(isPresented: $managingSpeakers) {
            SpeakerSettingsView(store: model.speakers, settings: settings)
        }
    }

    private var templateName: String {
        guard settings.templatePath.isEmpty else {
            return URL(fileURLWithPath: settings.templatePath).lastPathComponent
        }
        return model.templateEditor.customized ? "内蔵（編集済み）" : "内蔵"
    }

    /// 前の版では登録していない名前も入力できたので、今の値は一覧に無くても残す。
    private var ownNameChoices: [String] {
        settings.ownName.isEmpty || names.contains(settings.ownName) ? names : [settings.ownName] + names
    }

    private func loadNames() async {
        names = (try? await model.speakers.load())?.selectableNames ?? []
    }

    private func chooseTemplate() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "議事録のテンプレート（UTF-8 のテキスト）を選んでください。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard Self.isReadable(url.path) else {
            templateProblem = "選んだファイルを読めないため、変更していません。UTF-8 のテキストを選んでください。"
            return
        }
        settings.chooseTemplate(url)
        templateProblem = nil
    }

    private func checkTemplate() {
        // 開いている間に移動や改名をしていたら、今の場所を出す。
        settings.updateTemplate(settings.template, to: settings.template?.opened())
        templateProblem =
            settings.templatePath.isEmpty || Self.isReadable(settings.templatePath)
            ? nil : "テンプレートを読めません。選び直すか、内蔵を使ってください。保管済みの録音は、次に起動したときに処理します。"
    }

    /// 議事録を作るときと同じ条件で確かめる（`AppModel.enqueue`）。
    private static func isReadable(_ path: String) -> Bool {
        BuiltInTemplate.text(at: URL(fileURLWithPath: path)) != nil
    }
}
