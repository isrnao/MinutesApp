import AppKit
import MinutesPipeline
import SwiftUI

/// 内蔵テンプレートの編集中の内容。ウインドウを閉じても、保存していない編集はアプリの終了まで残す。
@Observable final class TemplateEditor {
    private let store: BuiltInTemplate
    var text = "" {
        didSet { if text != oldValue { message = nil } }
    }
    private var saved = ""
    /// 編集した写しがあるか（読めない写しも含む）。
    private(set) var customized = false
    private(set) var problem: String?
    private(set) var message: String?

    init(store: BuiltInTemplate) { self.store = store }

    var edited: Bool { text != saved }
    var canSave: Bool {
        edited && problem == nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func load() {
        // 開き直したときに、保存していない編集を消さない。
        guard !edited else { return }
        problem = nil
        message = nil
        do throws(BuiltInTemplate.Failure) {
            let original = try store.originalText()
            saved = original
            text = original
            if let custom = try store.editedText() {
                saved = custom
                text = custom
                customized = true
            } else {
                customized = false
            }
        } catch {
            customized = error == .editedUnreadable
            problem =
                customized
                ? "編集したテンプレートを読めません。「初期状態に戻す…」で直せます。"
                : "内蔵テンプレートを読めません。アプリの構成を確認してください。"
        }
    }

    func save() {
        do throws(BuiltInTemplate.Failure) {
            try store.save(text)
            saved = text
            customized = try store.editedText() != nil
            message = "保存しました"
        } catch {
            message = "保存できませんでした。空き容量を確認してください"
        }
    }

    func discardChanges() { text = saved }

    func reset() {
        do throws(BuiltInTemplate.Failure) {
            try store.reset()
            text = saved
            load()
            if problem == nil { message = "初期状態に戻しました" }
        } catch {
            message = "初期状態に戻せませんでした"
        }
    }
}

struct TemplateEditorView: View {
    @Bindable var editor: TemplateEditor
    let settings: AppSettings
    @State private var confirmingReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("議事録を作るときの指示と見出しです。保存すると、これから録音を終える会議に反映します。処理中の会議は変わりません。")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if !settings.templatePath.isEmpty {
                SettingProblem("いまは選んだファイルを使っています。内蔵を使うには、設定の「議事録」で「内蔵を使う」を押してください。")
            }
            if let problem = editor.problem { SettingProblem(problem) }
            PlainTextEditor(text: $editor.text, editable: editor.problem == nil)
                .frame(minHeight: 280)
            SettingNote(
                "{LANGUAGE}・{MEETING_DATE}・{MEETING_TIME} は、言語と会議の日時に置き換わります。「## 決定事項」と「## タスク」の見出しは、期限と次回日程の自動確認に使うため、残すことをおすすめします。"
            )
            HStack {
                Button("初期状態に戻す…") { confirmingReset = true }
                    .disabled(!editor.customized && !editor.edited)
                Spacer()
                if let message = editor.message { Text(message).font(.caption).foregroundStyle(.secondary) }
                Button("変更を取り消す") { editor.discardChanges() }
                    .disabled(!editor.edited)
                Button("保存") { editor.save() }
                    .keyboardShortcut("s")
                    .disabled(!editor.canSave)
            }
        }
        .padding()
        .frame(minWidth: 620, minHeight: 480)
        .onAppear { editor.load() }
        .confirmationDialog("内蔵テンプレートを初期状態に戻しますか？", isPresented: $confirmingReset) {
            Button("初期状態に戻す", role: .destructive) { editor.reset() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("編集した内容は消え、元に戻せません。「ファイルを選ぶ…」で選んだファイルは変わりません。")
        }
    }
}

/// 書いたとおりに残す編集欄。`TextEditor` は「---」や引用符を自動で置き換えることがあり、指示の書式が崩れる。
private struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    let editable: Bool

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        context.coordinator.attach(to: view)
        view.isRichText = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textContainerInset = NSSize(width: 4, height: 6)
        view.setAccessibilityLabel("内蔵テンプレートの本文")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scroll.documentView as? NSTextView else { return }
        view.isEditable = editable
        // 入力中（変換中を含む）は同じ内容なので、書き直さない。
        if view.string != text {
            view.string = text
            // 差し替える前の位置への「取り消す」を残さない。
            view.undoManager?.removeAllActions()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        private weak var view: NSTextView?

        init(text: Binding<String>) { self.text = text }

        /// 取り消し・やり直しでは `textDidChange` が届かないことがあるので、終わった通知でも値をそろえる。
        func attach(to view: NSTextView) {
            self.view = view
            view.delegate = self
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(didUndo), name: name, object: nil)
            }
        }

        func textDidChange(_ notification: Notification) { sync() }

        @objc private func didUndo(_ notification: Notification) {
            guard let manager = notification.object as? UndoManager, manager === view?.undoManager else { return }
            sync()
        }

        private func sync() {
            guard let view, view.string != text.wrappedValue else { return }
            text.wrappedValue = view.string
        }
    }
}
