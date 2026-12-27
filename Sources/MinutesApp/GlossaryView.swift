import MinutesCore
import MinutesPipeline
import SwiftUI

/// 用語集の一覧と編集（`glossary.json`）。登録するのは正しい書き方と補足だけで、誤認の形は登録しない。
/// 保存すると、次に作る議事録から効く（名前付けを待っている会議にも効く）。
struct GlossaryView: View {
    private struct Row: Identifiable, Equatable {
        let id = UUID()
        var entry: GlossaryEntry
    }

    let store: GlossaryStore
    @State private var rows: [Row] = []
    @State private var saved: [GlossaryEntry] = []
    @State private var query = ""
    @State private var message: String?
    /// 読めなかったファイルを、空の一覧で上書きしない。
    @State private var unreadable = false
    @FocusState private var focused: UUID?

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
                            .focused($focused, equals: row.id)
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
                "補足の先頭に読みをかなで書くと、見つけやすくなります。言い方が複数あれば「、」で並べます（例: PoC に「ピーオーシー、ポック。概念実証」）。英字の用語には読みが要ります。英単語に書き起こされる用語は、読みの後ろに英字も並べられます（例: Loom に「ルーム、room。動画の共有サービス」）。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("用語を足す") {
                    query = ""
                    let row = Row(entry: GlossaryEntry(term: ""))
                    rows.append(row)
                    focused = row.id
                }
                .disabled(unreadable)
                Spacer()
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                Button("元に戻す") { rows = saved.map { Row(entry: $0) } }
                    .disabled(!edited)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!edited || unreadable)
            }
        }
        .padding()
        .frame(minWidth: 620, minHeight: 440)
        .task { await load() }
    }

    private func load() async {
        // 開き直したときに、保存していない編集を消さない。
        guard !edited else { return }
        do {
            saved = try await store.load()
            rows = saved.map { Row(entry: $0) }
            unreadable = false
        } catch {
            unreadable = true
            message = "用語集のファイルを読めません。上書きを防ぐため、編集を止めています"
        }
    }

    private func save() {
        let cleaned = GlossaryEntry.cleaned(rows.map(\.entry))
        Task {
            do {
                try await store.save(cleaned)
                saved = cleaned
                rows = cleaned.map { Row(entry: $0) }
                message = "保存しました（次の議事録から効きます）"
            } catch {
                message = "保存できませんでした"
            }
        }
    }
}
