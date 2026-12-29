import AppKit
import MinutesCore
import MinutesPipeline
import SwiftUI

/// 原文を編集可能なテキスト欄に読み込まず、選択した一か所だけを保存する。
struct CorrectionView: View {
    @State var document: MinutesCorrection
    let entries: [GlossaryEntry]
    let register: @MainActor (GlossaryEntry) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var selected: MinutesCorrection.Selection?
    @State private var editing: MinutesCorrection.Selection?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(document.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
            HStack(alignment: .top, spacing: 16) {
                SelectionText(document: document, selected: $selected, editing: $editing)
                    .frame(minWidth: 380, maxWidth: .infinity, minHeight: 490, maxHeight: .infinity)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                Divider()
                panel.frame(width: 320).frame(maxHeight: .infinity, alignment: .top)
            }
            HStack {
                Text(message ?? " ").lineLimit(2)
                Spacer()
                // 入力の途中で閉じて、書いた内容を失わせない。
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(editing == nil ? .cancelAction : nil)
                    .disabled(editing != nil)
            }
        }
        .padding(18)
        .frame(minWidth: 780, idealWidth: 880, minHeight: 610, idealHeight: 640)
        .interactiveDismissDisabled(editing != nil)
    }

    /// 右側の欄。語を選ぶ所から保存まで、本文を見ながら同じ画面で進める。
    @ViewBuilder private var panel: some View {
        if let editing {
            GlossaryForm(
                correction: .init(document: document, selection: editing), existing: entries,
                onClose: { self.editing = nil },
                submit: { entry, add in await save(entry, for: editing, registers: add) }
            )
            .id(editing.id)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Text("語の修正").font(.headline)
                VStack(alignment: .leading, spacing: 4) {
                    Text("修正前").font(.caption).foregroundStyle(.secondary)
                    Text(selected?.original ?? "本文の語を選択してください")
                        .foregroundStyle(selected == nil ? .secondary : .primary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Text("1行以内で選択　⌘Fで検索").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("選択した語を修正") { editing = selected }
                        .disabled(selected == nil).keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private func save(
        _ entry: GlossaryEntry, for selection: MinutesCorrection.Selection, registers: Bool
    ) async -> String? {
        do {
            document = try await document.replacing(selection, with: entry.term)
        } catch MinutesCorrection.Failure.changed {
            return "ファイルが変更されています。閉じてからもう一度開いてください。"
        } catch {
            return "修正を保存できませんでした。ファイルの状態を確認してください。"
        }
        selected = nil
        if registers, let error = await register(entry) {
            message = "議事録は修正しましたが、用語は未登録です。\(error)"
        } else {
            message = registers ? "議事録を修正し、用語を追加しました" : "議事録を修正しました"
        }
        return nil
    }
}

private struct SelectionText: NSViewRepresentable {
    let document: MinutesCorrection
    @Binding var selected: MinutesCorrection.Selection?
    @Binding var editing: MinutesCorrection.Selection?

    final class TextView: NSTextView {
        var correct: ((NSRange) -> Void)?
        /// 右の欄で入力している間は、別の語に切り替えて入力を失わせない。
        var canCorrect = true

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = super.menu(for: event) ?? NSMenu()
            if canCorrect, selectedRange().length > 0 {
                let item = NSMenuItem(title: "選択した語を修正", action: #selector(startCorrection), keyEquivalent: "")
                item.target = self
                menu.insertItem(item, at: 0)
            }
            return menu
        }

        @objc private func startCorrection() { correct?(selectedRange()) }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SelectionText
        init(_ parent: SelectionText) { self.parent = parent }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.selected = parent.document.selection(view.selectedRange())
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let view = TextView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.containerSize = NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.usesFindBar = true
        view.textContainerInset = NSSize(width: 10, height: 10)
        view.font = .systemFont(ofSize: 14)
        view.string = document.body
        view.delegate = context.coordinator
        view.correct = { [weak coordinator = context.coordinator] range in
            guard let parent = coordinator?.parent else { return }
            parent.editing = parent.document.selection(range)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? TextView else { return }
        view.canCorrect = editing == nil
        guard view.string != document.body else { return }
        let origin = scroll.contentView.bounds.origin
        view.delegate = nil
        view.string = document.body
        view.setSelectedRange(NSRange(location: 0, length: 0))
        scroll.contentView.scroll(to: origin)
        view.delegate = context.coordinator
    }
}
