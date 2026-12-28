import AppKit
import MinutesCore
import MinutesPipeline
import SwiftUI

/// メニューバーに常駐するアプリ。
@main
struct MinutesApp: App {
    @State private var model = AppModel()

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
        Window("内蔵テンプレート", id: "template") {
            TemplateEditorView(editor: model.templateEditor, settings: model.settings)
        }
    }
}

/// メニューバーの印。優先する順と読み上げの文は `MenuBarIcon` が決める。
private struct MenuBarLabel: View {
    let model: AppModel

    var body: some View {
        let icon = MenuBarIcon(
            recording: model.phase.isRecording, permissionMissing: model.permissionProblem != nil,
            watching: model.phase == .watching, progress: model.monitor.progress,
            awaitingNames: model.monitor.awaitingNames, busy: model.monitor.busy)
        let label = MenuBarIcon.accessibilityLabel(
            recording: model.phase.isRecording, permissionProblem: model.permissionProblem,
            watching: model.phase == .watching, summary: model.monitor.summary)
        // MenuBarExtra は `.accessibilityLabel` をステータス項目へ渡さないので、画像の説明に入れる。
        Image(nsImage: Self.image(for: icon, description: label))
            .task { model.start() }
    }

    private static func image(for icon: MenuBarIcon, description: String) -> NSImage {
        let image =
            if case .writing(let percent) = icon {
                ProgressIcon.image(percent: percent)
            } else {
                NSImage(systemSymbolName: icon.symbolName ?? "waveform", accessibilityDescription: nil) ?? NSImage()
            }
        // 円の画像は使い回すので、写しに説明を付ける。
        guard let labeled = image.copy() as? NSImage else { return image }
        labeled.accessibilityDescription = description
        return labeled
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
        case .watching:
            Button("自動録音を停止") { model.stopWatching() }
            manualRecording
        case .idle:
            if model.settings.watchedApps.isEmpty {
                Button("自動録音の対象アプリを選ぶ…") { showSettings(.recording) }
            } else {
                Button("自動録音を開始") { model.startWatching() }
            }
            manualRecording
        }
    }

    private var manualRecording: some View {
        Menu("手動で録音") {
            let candidates = model.manualRecordingCandidates()
            if candidates.isEmpty { Text("録音できるアプリがありません") }
            ForEach(candidates, id: \.pid) { candidate in
                Button(candidate.name) { model.startManualRecording(pid: candidate.pid, appName: candidate.name) }
            }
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
            if let hint = model.relaunchHint { Text(hint) }
            Button("権限を確認…") { showSettings(.general) }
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

extension AppModel.Phase {
    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}

/// 処理中のメニューバーのアイコン（進み具合で埋まる円）。テンプレート画像にして、明るい表示と暗い表示に合わせる。
enum ProgressIcon {
    private static var cache: [Int: NSImage] = [:]

    /// 5% ごとに描き分ける（描き直しを減らすため）。
    static func image(percent: Int) -> NSImage {
        let step = min(max(percent, 0), 100) / 5 * 5
        if let image = cache[step] { return image }
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let circle = rect.insetBy(dx: 3, dy: 3)
            let track = NSBezierPath(ovalIn: circle)
            track.lineWidth = 1.5
            NSColor.black.withAlphaComponent(0.35).setStroke()
            track.stroke()
            guard step > 0 else { return true }
            // 上（12 時）から時計回りに埋める。
            let wedge = NSBezierPath()
            let center = NSPoint(x: rect.midX, y: rect.midY)
            wedge.move(to: center)
            wedge.appendArc(
                withCenter: center, radius: circle.width / 2, startAngle: 90,
                endAngle: 90 - 360 * CGFloat(step) / 100, clockwise: true)
            wedge.close()
            NSColor.black.setFill()
            wedge.fill()
            return true
        }
        image.isTemplate = true
        cache[step] = image
        return image
    }
}
