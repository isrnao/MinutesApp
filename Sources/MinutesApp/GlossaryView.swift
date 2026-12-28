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
            Text("会議でよく出る言葉の、正しい書き方を登録します。音の似た別の言葉に書き起こされた所を、話の流れを確かめてから直し、議事録を作ります。文字起こしの原文は変えません。")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("検索", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Spacer()
                Text("\(rows.count) 件").foregroundStyle(.secondary)
                Button("議事録を修正…") { chooseMinutes() }
                    .disabled(edited || unreadable)
                    .help("Markdownの議事録から誤認識を直し、用語集にも登録できます")
            }
            HStack {
                Text("用語").frame(width: 180, alignment: .leading)
                Text("補足（読み。意味や所属など）").frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            List {
                ForEach(filtered) { $row in
                    HStack {
                        TextField("例: POP", text: $row.entry.term)
                            .frame(width: 180)
                            .accessibilityLabel("用語")
                        TextField("例: ポップ。店頭に設置する販促物", text: $row.entry.note)
                            .accessibilityLabel("補足")
                        if row.entry.needsReading {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                                .help("補足の先頭に、読みをかなで書いてください。読みが無いと、書き間違いを見つけられません。")
                                .accessibilityLabel("読みがありません")
                        }
                        Button {
                            editing = row
                        } label: {
                            Image(systemName: "sparkles")
                        }
                        .buttonStyle(.borderless).help("Mac内で補足の候補を作成")
                        .accessibilityLabel("補足の候補を作成")
                        .disabled(edited)
                        Button {
                            rows.removeAll { $0.id == row.id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("この用語を消す")
                        .accessibilityLabel("この用語を消す")
                    }
                }
            }
            .frame(minHeight: 240)
            .overlay {
                if rows.isEmpty, !unreadable {
                    Text("まだ用語がありません。「用語を足す」で登録します。").foregroundStyle(.secondary)
                }
            }
            Text(
                "用語だけで登録できます。英語や独自の読みには、補足の先頭にかなを入れてください（例　ピーオーシー、ポック。概念実証）。きらめきのボタンで補足の候補を作れます。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("用語を足す") { adding = true }
                    .disabled(unreadable || edited)
                Spacer()
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                } else if edited {
                    Text("別の操作の前に変更を保存してください。").font(.caption)
                }
                Button("元に戻す") { rows = saved.map { Row(entry: $0) } }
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
            message = "用語集のファイルを読めません。上書きを防ぐため、編集を止めています"
        }
    }

    private func add(_ entry: GlossaryEntry) async -> String? {
        guard !unreadable else { return "用語集を読み込めません。" }
        guard !saved.contains(where: { $0.term == entry.term }) else { return "すでに登録されています。" }
        let result = await persist(saved + [entry])
        if result == nil {
            query = ""
            message = "登録しました（次の議事録から効きます）"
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
            panel.directoryURL = OutputFolder(root: outputFolder).protocolsDirectory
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
