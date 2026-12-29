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
        VStack(alignment: .leading, spacing: 10) {
            Text(document.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
            Text("本文の直したい語を選択してください。修正はこのファイルに保存し、末尾の文字起こしと録音は変更しません。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SelectionText(document: document, selected: $selected, editing: $editing)
                .frame(minHeight: 290)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
            if let message { Text(message).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text("1行の中で選択　⌘F で検索").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("選択箇所を修正…") { editing = selected }
                    .disabled(selected == nil).keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(minWidth: 650, idealWidth: 760, minHeight: 440, idealHeight: 550)
        .sheet(item: $editing) { selection in
            GlossaryForm(correction: .init(document: document, selection: selection), existing: entries) { entry, add in
                do {
                    document = try await document.replacing(selection, with: entry.term)
                } catch MinutesCorrection.Failure.changed {
                    return "ファイルが変更されています。閉じてからもう一度開いてください。"
                } catch {
                    return "修正を保存できませんでした。ファイルの状態を確認してください。"
                }
                selected = nil
                if add, let error = await register(entry) {
                    message = "本文は修正しましたが、用語は未登録です。\(error)"
                } else {
                    message = add ? "本文を修正し、用語集にも登録しました。" : "選択した箇所を修正しました。"
                }
                return nil
            }
        }
    }
}

private struct SelectionText: NSViewRepresentable {
    let document: MinutesCorrection
    @Binding var selected: MinutesCorrection.Selection?
    @Binding var editing: MinutesCorrection.Selection?

    final class TextView: NSTextView {
        var correct: ((NSRange) -> Void)?

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = super.menu(for: event) ?? NSMenu()
            if selectedRange().length > 0 {
                let item = NSMenuItem(title: "選択箇所を修正…", action: #selector(startCorrection), keyEquivalent: "")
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
        guard let view = scroll.documentView as? TextView, view.string != document.body else { return }
        let origin = scroll.contentView.bounds.origin
        view.delegate = nil
        view.string = document.body
        view.setSelectedRange(NSRange(location: 0, length: 0))
        scroll.contentView.scroll(to: origin)
        view.delegate = context.coordinator
    }
}
