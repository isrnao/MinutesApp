import AppKit
import MinutesCore
import MinutesPipeline
import SwiftUI

/// メニューバーに常駐するアプリ。
@main
struct GijinekoApp: App {
    /// アプリが終わるまで持つロック。
    private static var launchLease: FileLease?
    @State private var model: AppModel

    init() {
        // `AppModel` は作るだけでデータのファイルに触るので、その前に確かめる。
        switch SingleLaunch.claim(AppIdentity.defaultDataDirectory()) {
        case .first(let lease): Self.launchLease = lease
        case .alreadyRunning: SingleLaunch.explainAndQuit()
        case .unknown: break
        }
        _model = State(initialValue: AppModel())
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        Settings {
            SettingsView(model: model, settings: model.settings)
        }
        Window("用語集", id: "glossary") {
            GlossaryView(store: model.glossary, outputFolder: model.settings.outputFolder)
        }
        Window("標準テンプレート", id: "template") {
            TemplateEditorView(editor: model.templateEditor, settings: model.settings)
        }
    }
}

/// メニューバーの印。優先する順と読み上げの文は `MenuBarIcon` が決める。
private struct MenuBarLabel: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let icon = MenuBarIcon(
            recording: model.phase.isRecording, permissionMissing: model.permissionProblem != nil,
            watching: model.phase == .watching, progress: model.monitor.progress,
            awaitingNames: model.monitor.awaitingNames, busy: model.monitor.busy)
        let label = MenuBarIcon.accessibilityLabel(
            recording: model.phase.isRecording, permissionProblem: model.permissionProblem,
            watching: model.phase == .watching, summary: model.monitor.summary)
        MenuAnimation(icon: icon, label: label)
            .task {
                model.openSettings = {
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                }
                model.start()
            }
    }
}

/// 常駐メニュー。上から録音、要対応、処理、共通の操作の順。会議名・話者名・パスは出さない。
struct MenuContent: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        recording
        Divider()
        // 中身の無い区切りを出さない。
        if hasStatus {
            attention
            processing
            Divider()
        }
        Button("議事録と録音…") { model.library.openList() }
        Button("用語集…") {
            openWindow(id: "glossary")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("設定…") { showSettings() }
            .keyboardShortcut(",")
        Button("終了") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    @ViewBuilder private var recording: some View {
        switch model.phase {
        case .recording(let app, let confirmingEnd):
            Text("録音中（\(app)）" + (confirmingEnd ? "・終了を確認中" : ""))
            Button("録音を停止") { Task { await model.stopRecording() } }
            if model.canDecline { Button("録音を停止して削除") { Task { await model.declineRecording() } } }
        case .watching:
            Button("自動録音を停止") { model.stopWatching() }
            manualRecording
        case .idle:
            Button("自動録音を開始") { model.startWatching() }
            manualRecording
        }
    }

    private var manualRecording: some View {
        Menu("手動で録音") {
            let playing = model.recordingCandidates.filter(\.isPlaying)
            let others = model.recordingCandidates.filter { !$0.isPlaying }
            if !playing.isEmpty {
                Section("音声出力中") { recordingButtons(playing) }
            }
            if !others.isEmpty {
                Section("その他のアプリ") { recordingButtons(others) }
            }
            if model.recordingCandidates.isEmpty { Text("録音するアプリで音声を再生してください") }
        }
    }

    private func recordingButtons(_ candidates: [SystemSnapshotProvider.Candidate]) -> some View {
        ForEach(candidates, id: \.appID) { candidate in
            Button(candidate.name) { model.startManualRecording(candidate) }
        }
    }

    private var hasStatus: Bool {
        let summary = model.monitor.summary
        return model.permissionProblem != nil || !model.problems.isEmpty || !model.results.attention.isEmpty
            || model.results.latest != nil || model.underMemoryPressure || summary.namingTitle != nil
            || !summary.lines.isEmpty
    }

    @ViewBuilder private var attention: some View {
        if let problem = model.permissionProblem {
            Text(problem)
            Button("アクセス許可を設定…") { showSettings(.general) }
        }
        ForEach(model.problems, id: \.self) { problem in
            Text(problem.message)
            if let action = problem.action {
                Button(action.title) { showSettings(action.pane) }
            }
        }
        // 1 件ずつ出し、開いたら次を出す。
        if let meeting = model.results.attention.first {
            let others = model.results.attention.count - 1
            Text((meeting.message ?? "") + (others > 0 ? "　ほか\(others)件" : ""))
            Button(meeting.actionTitle) { model.open(meeting) }
        }
        if let title = model.monitor.summary.namingTitle {
            Button(title) { model.showPendingNaming() }
        }
    }

    @ViewBuilder private var processing: some View {
        ForEach(model.monitor.summary.lines, id: \.self) { Text($0) }
        if model.underMemoryPressure { Text("メモリ不足で処理が遅れる場合があります") }
        if let meeting = model.results.latest {
            Button(meeting.actionTitle) { model.open(meeting) }
        }
    }

    /// `pane` を渡さなければ、前に開いていたペインを出す。
    private func showSettings(_ pane: SettingsPane? = nil) {
        if let pane { model.settings.pane = pane }
        openSettings()
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension MeetingRecorder.Phase {
    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}
