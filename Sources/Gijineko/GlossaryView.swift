import AppKit
import MinutesCore
import MinutesPipeline
import SwiftUI
import UniformTypeIdentifiers

/// 用語集の一覧と編集（`glossary.json`）。登録するのは正しい書き方と補足だけで、誤認の形は登録しない。
/// 保存すると、次に作る議事録から効く（名前付けを待っている会議にも効く）。
struct GlossaryView: View {
    private struct Row: Identifiable, Equatable {
        let id = UUID()
        var entry: GlossaryEntry
    }

    let store: GlossaryStore
    let outputFolder: URL?
    @State private var busy = false
    @State private var adding = false
    @State private var editing: Row?
    @State private var file: MinutesCorrection?
    @State private var rows: [Row] = []
    @State private var saved: [GlossaryEntry] = []
    @State private var query = ""
    @State private var message: String?
    /// 読めなかったファイルを、空の一覧で上書きしない。
    @State private var unreadable = false

    private var edited: Bool { rows.map(\.entry) != saved }

    private var filtered: [Binding<Row>] {
        $rows.filter { row in
            query.isEmpty || row.wrappedValue.entry.term.localizedCaseInsensitiveContains(query)
                || row.wrappedValue.entry.note.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("検索", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Spacer()
                Text("\(rows.count) 件").foregroundStyle(.secondary)
                Button("議事録の誤りを修正…") { chooseMinutes() }
                    .disabled(edited || unreadable)
            }
            HStack {
                Text("用語").frame(width: 180, alignment: .leading)
                Text("補足").frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            List {
                ForEach(filtered) { $row in
                    HStack {
                        TextField("例: POP", text: $row.entry.term)
                            .frame(width: 180)
                            .accessibilityLabel("用語")
                        TextField("例: ポップ。店頭に設置する販促物", text: $row.entry.note)
                            .accessibilityLabel("補足")
                        // 印の場所は空けておき、入力の途中で欄の幅を変えない。
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .help("補足の先頭に、読みをかなで入力してください。読みが無いと、誤りを見つけられません。")
                            .accessibilityLabel("読みがありません")
                            .opacity(row.entry.needsReading ? 1 : 0)
                            .accessibilityHidden(!row.entry.needsReading)
                        Button("候補を作成…") { editing = row }
                            .controlSize(.small)
                            .accessibilityLabel("補足の候補を作成")
                            .disabled(edited)
                        Button {
                            rows.removeAll { $0.id == row.id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("用語を削除")
                        .accessibilityLabel("用語を削除")
                    }
                    .listRowSeparator(.visible)
                }
            }
            .frame(minHeight: 240)
            .overlay {
                if rows.isEmpty, !unreadable {
                    Text("用語はありません").foregroundStyle(.secondary)
                }
            }
            Text("補足の書き方: 読み（かな）。意味や所属　例: ピーオーシー、ポック。概念実証")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("用語を追加…") { adding = true }
                    .disabled(unreadable || edited)
                Spacer()
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                } else if edited {
                    Text("未保存の変更があります").font(.caption)
                }
                Button("変更を取り消す") { rows = saved.map { Row(entry: $0) } }
                    .disabled(!edited)
                Button("保存") {
                    // 確定した編集は画面を閉じても保存を続ける。
                    Task { message = await persist(GlossaryEntry.cleaned(rows.map(\.entry))) ?? "保存しました" }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!edited || unreadable)
            }
        }
        .padding()
        .frame(minWidth: 620, minHeight: 440)
        .disabled(busy)
        .onChange(of: edited) { _, changed in if changed { message = nil } }
        .task { await load() }
        .sheet(isPresented: $adding) {
            GlossaryForm(existing: saved, submit: { entry, _ in await add(entry) })
        }
        .sheet(item: $editing) { row in
            GlossaryForm(existing: saved, editing: row.entry) { entry, _ in
                await persist(rows.map { $0.id == row.id ? entry : $0.entry })
            }
        }
        .sheet(item: $file) { document in
            CorrectionView(document: document, entries: saved, register: add)
        }
    }

    private func load() async {
        // 開き直したときに、保存していない編集を消さない。
        guard !edited, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            saved = try await store.load()
            rows = saved.map { Row(entry: $0) }
            unreadable = false
        } catch {
            unreadable = true
            message = "用語集のファイルを読めません。上書きを防ぐため、編集できません。"
        }
    }

    private func add(_ entry: GlossaryEntry) async -> String? {
        guard !unreadable else { return "用語集を読み込めません。" }
        guard !saved.contains(where: { $0.term == entry.term }) else { return "登録済みの用語です。" }
        let result = await persist(saved + [entry])
        if result == nil {
            query = ""
            message = "用語を追加しました"
        }
        return result
    }

    private func persist(_ entries: [GlossaryEntry]) async -> String? {
        guard !busy, !unreadable else { return "用語集を保存できません。" }
        busy = true
        defer { busy = false }
        do {
            guard try await store.save(entries, ifUnchangedFrom: saved) else {
                return "用語集が変更されました。開き直してください。"
            }
            saved = entries
            rows = entries.map { Row(entry: $0) }
            return nil
        } catch {
            return "用語集を保存できませんでした。"
        }
    }

    private func chooseMinutes() {
        let panel = NSOpenPanel()
        panel.title = "修正する議事録を選択"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        if let outputFolder {
            panel.directoryURL = OutputFolder(root: outputFolder).minutesDirectoryToBrowse
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        // 選択したファイルの読み込みが済むまでは新しい選択を受け付けない。
        Task {
            defer { busy = false }
            do {
                file = try await MinutesCorrection.open(url)
            } catch {
                message = "議事録を開けません。文字コードと全文の区切りを確認してください。"
            }
        }
    }
}
