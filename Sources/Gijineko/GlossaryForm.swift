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
        submit: @escaping @MainActor (GlossaryEntry, Bool) async -> String?
    ) {
        self.correction = correction
        self.existing = existing
        self.editing = editing
        self.submit = submit
        _term = State(initialValue: editing?.term ?? "")
        _note = State(initialValue: editing?.note ?? "")
    }

    private var cleaned: String { term.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var duplicate: Bool { editing == nil && existing.contains { $0.term == cleaned } }
    private var valid: Bool {
        !cleaned.isEmpty && !cleaned.contains(where: \.isNewline) && cleaned != correction?.selection.original
    }
    private var action: String {
        if correction == nil { return editing == nil ? "登録" : "保存" }
        return register && !duplicate ? "修正して登録" : "今回だけ修正"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(correction != nil ? "選択した箇所を修正" : editing == nil ? "用語を足す" : "補足を編集")
                .font(.title2.bold())
            if let correction {
                LabeledContent("修正前") { Text(correction.selection.original).lineLimit(2) }
            }
            TextField("正しい表記", text: $term, prompt: Text("例　販促物"))
                .textFieldStyle(.roundedBorder).focused($focused).disabled(editing != nil)
                .onChange(of: cleaned) { _, _ in
                    if note == accepted { note = "" }
                    accepted = nil
                    candidate = nil
                    status = nil
                    failure = nil
                }
            if let correction {
                let context = correction.document.suggestion(for: correction.selection, term: cleaned)
                Text("\(context.before)【\(cleaned.isEmpty ? correction.selection.original : cleaned)】\(context.after)")
                    .font(.callout).lineLimit(4).frame(maxWidth: .infinity, alignment: .leading)

                Toggle("今後のために用語集にも登録", isOn: $register)
            }
            if register {
                if duplicate {
                    Text("登録済みです。既存の補足は変更しません。").foregroundStyle(.secondary)
                } else {
                    noteEditor
                }
            }
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) {
                    let entry = GlossaryEntry(term: cleaned, note: note.trimmingCharacters(in: .whitespacesAndNewlines))
                    let shouldRegister = register && !duplicate
                    saving = true
                    // 確定した書き込みは画面の再描画にかかわらず完了させる。
                    Task {
                        failure = await submit(entry, shouldRegister)
                        saving = false
                        if failure == nil { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid || (correction == nil && duplicate))
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .padding(22)
        .frame(width: 500)
        .onAppear { focused = editing == nil }
    }

    private struct Request: Equatable {
        var term: String
        var retry: Int
    }

    private var noteEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("補足（任意）").font(.headline)
            TextField("読み。意味や所属など", text: $note, prompt: Text("例　ポップ。店頭の販促物"))
                .textFieldStyle(.roundedBorder)
            HStack {
                if running { ProgressView().controlSize(.small) }
                if let candidate {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("AIの候補", systemImage: "sparkles").font(.caption)
                        Text(candidate).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(note.isEmpty ? "採用" : "候補に置き換える") {
                        accepted = candidate
                        note = candidate
                        self.candidate = nil
                        status = "補足に反映しました。必要に応じて編集できます。"
                    }
                } else {
                    Text(status ?? "用語を入力するとMac内で候補を作ります。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if valid && !running {
                        Button("候補を作成") { retry += 1 }
                    }
                }
            }
            .padding(10)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            Text("候補は採用したときだけ補足に入ります。空欄でも登録できます。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task(id: Request(term: cleaned, retry: retry)) { await generate() }
    }

    private func generate() async {
        let value = cleaned
        running = false
        candidate = nil
        status = nil
        guard valid else { return }
        do {
            try await Task.sleep(for: Tuning.glossaryNoteDelay)
            try Task.checkCancellation()
            running = true
            status = "Mac内で候補を作成中…"
            let input =
                correction.map { $0.document.suggestion(for: $0.selection, term: value) }
                ?? GlossarySuggestion(term: value)
            let result = try await Composition.suggestNote(input)
            guard !Task.isCancelled, value == cleaned else { return }
            candidate = result
            if result == nil { status = "読みを特定できませんでした。手入力できます。" }
        } catch {
            guard !Task.isCancelled, value == cleaned else { return }
            status = "候補を作成できませんでした。手入力できます。"
        }
        running = false
    }
}
