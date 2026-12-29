import MinutesCore
import MinutesPipeline
import MinutesRuntime
import SwiftUI

struct GlossaryForm: View {
    struct Correction {
        let document: MinutesCorrection
        let selection: MinutesCorrection.Selection
    }

    let correction: Correction?
    let existing: [GlossaryEntry]
    let editing: GlossaryEntry?
    /// ほかの画面の中に置くときの閉じ方。無ければ、重ねて出した画面として自分を閉じる。
    let onClose: (() -> Void)?
    /// エラーのときだけメッセージを返す。利用者の入力を残して再試行できる。
    let submit: @MainActor (GlossaryEntry, Bool) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var term: String
    @State private var note: String
    @State private var register = true
    @State private var accepted: String?
    @State private var candidate: String?
    @State private var status: String?
    @State private var running = false
    @State private var saving = false
    @State private var failure: String?
    @State private var retry = 0
    @FocusState private var focused: Bool

    init(
        correction: Correction? = nil, existing: [GlossaryEntry], editing: GlossaryEntry? = nil,
        onClose: (() -> Void)? = nil, submit: @escaping @MainActor (GlossaryEntry, Bool) async -> String?
    ) {
        self.correction = correction
        self.existing = existing
        self.editing = editing
        self.onClose = onClose
        self.submit = submit
        _term = State(initialValue: editing?.term ?? "")
        _note = State(initialValue: editing?.note ?? "")
    }

    private var cleaned: String { term.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var duplicate: Bool { editing == nil && existing.contains { $0.term == cleaned } }
    private var valid: Bool {
        !cleaned.isEmpty && !cleaned.contains(where: \.isNewline) && cleaned != correction?.selection.original
    }
    private var registers: Bool { register && !duplicate }
    private var title: String {
        correction != nil ? "語の修正" : editing == nil ? "用語の追加" : "補足の編集"
    }
    private var action: String {
        if correction == nil { return editing == nil ? "用語を追加" : "補足を保存" }
        return registers ? "修正して用語を追加" : "この箇所を修正"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(onClose == nil ? .title2.bold() : .headline)
            if let correction {
                field("修正前") { Text(correction.selection.original).lineLimit(1).truncationMode(.middle) }
            }
            field("正しい表記") {
                TextField("正しい表記", text: $term, prompt: Text("例: 販促物"))
                    .textFieldStyle(.roundedBorder).focused($focused).disabled(editing != nil)
                    .onChange(of: cleaned) { _, _ in
                        if note == accepted { note = "" }
                        accepted = nil
                        candidate = nil
                        status = nil
                        failure = nil
                    }
            }
            if let correction {
                Text(preview(correction)).font(.callout).lineLimit(3, reservesSpace: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Toggle("用語集にも追加", isOn: $register)
            }
            noteEditor.disabled(!registers)
            // 出ていないときも場所を空けておき、ボタンを動かさない。
            Text(failure ?? " ").font(.callout).foregroundStyle(.red).lineLimit(2, reservesSpace: true)
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("キャンセル") { close() }.keyboardShortcut(.cancelAction)
                Button(action) {
                    let entry = GlossaryEntry(term: cleaned, note: note.trimmingCharacters(in: .whitespacesAndNewlines))
                    let shouldRegister = registers
                    saving = true
                    // 確定した書き込みは画面の再描画にかかわらず完了させる。
                    Task {
                        failure = await submit(entry, shouldRegister)
                        saving = false
                        if failure == nil { close() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid || (correction == nil && duplicate))
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .padding(onClose == nil ? 22 : 0)
        .frame(width: onClose == nil ? 500 : nil)
        .onAppear { focused = editing == nil }
    }

    /// 直した後の文。直す語が必ず見えるよう、同じ行の前後だけを短く出す。
    private func preview(_ correction: Correction) -> String {
        let context = correction.document.suggestion(for: correction.selection, term: cleaned)
        let before = context.before.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? ""
        let after = context.after.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).first ?? ""
        let term = cleaned.isEmpty ? correction.selection.original : cleaned
        return "\(before.suffix(20))【\(term)】\(after.prefix(20))"
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    private func field(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            content()
        }
    }

    private struct Request: Equatable {
        var term: String
        var retry: Int
        var registers: Bool
    }

    private var noteEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            field("補足（任意）: 読み（かな）。意味や所属") {
                TextField("補足", text: $note, prompt: Text("例: ポップ。店頭の販促物"))
                    .textFieldStyle(.roundedBorder)
            }
            suggestion
        }
        .task(id: Request(term: cleaned, retry: retry, registers: registers)) { await generate() }
    }

    /// 候補の場所。作成の前も途中も後も、同じ高さにする。
    private var suggestion: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("AIの候補").font(.caption).foregroundStyle(.secondary)
                if running { ProgressView().controlSize(.mini) }
                Spacer()
            }
            .frame(height: 16)
            Text(suggestionText)
                .font(.callout)
                .foregroundStyle(candidate == nil ? .secondary : .primary)
                .lineLimit(4, reservesSpace: true)
                .help(candidate ?? "")
            HStack {
                Spacer()
                if candidate == nil {
                    Button("候補を作成") { retry += 1 }.disabled(!valid || running)
                } else {
                    Button(note.isEmpty ? "補足に入力" : "補足を候補に置き換え") {
                        accepted = candidate
                        note = candidate ?? ""
                        candidate = nil
                        status = "補足に入力しました"
                    }
                }
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var suggestionText: String {
        if duplicate { return "登録済みの用語です。補足は変わりません。" }
        guard registers else { return " " }
        return candidate ?? status ?? (valid ? "作成中…" : "用語を入力すると表示します")
    }

    private func generate() async {
        let value = cleaned
        running = false
        candidate = nil
        status = nil
        guard valid, registers else { return }
        do {
            try await Task.sleep(for: Tuning.glossaryNoteDelay)
            try Task.checkCancellation()
            running = true
            status = "作成中…"
            let input =
                correction.map { $0.document.suggestion(for: $0.selection, term: value) }
                ?? GlossarySuggestion(term: value)
            let result = try await Composition.suggestNote(input)
            guard !Task.isCancelled, value == cleaned else { return }
            candidate = result
            if result == nil { status = "読みを特定できませんでした" }
        } catch {
            guard !Task.isCancelled, value == cleaned else { return }
            status = "候補を作成できませんでした"
        }
        running = false
    }
}
