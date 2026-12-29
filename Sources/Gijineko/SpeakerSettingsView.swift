import MinutesCore
import MinutesPipeline
import SwiftUI

struct SpeakerSettingsView: View {
    let store: SpeakerStore
    let settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var speakers: [KnownVoice] = []
    @State private var ready = false
    @State private var busy = false
    @State private var message: String?
    @State private var selected: Int?
    @State private var draft = ""
    @State private var confirmingDelete = false
    @State private var confirmingReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("話者を管理").font(.title2.bold())
                Spacer()
                Button("再読み込み", systemImage: "arrow.clockwise") { Task { await reload() } }
            }
            Text("変更は次の声の照合から使います。過去の文字起こしや議事録は変わりません。")
                .foregroundStyle(.secondary)
            List(selection: $selected) {
                ForEach(Array(speakers.enumerated()), id: \.offset) { index, speaker in
                    if !speaker.isSynthetic {
                        HStack {
                            Text(speaker.name).lineLimit(1)
                            Spacer()
                            Text(speaker.hasCurrentVoice ? "声を登録済み" : (hasVoice(speaker) ? "声の再登録が必要" : "名前のみ"))
                                .foregroundStyle(.secondary)
                        }.tag(index)
                    }
                }
            }
            .overlay {
                if ready && speakers.allSatisfy(\.isSynthetic) {
                    Text("登録した話者はいません").foregroundStyle(.secondary)
                }
            }
            .onChange(of: selected) { _, index in draft = index.map { speakers[$0].name } ?? "" }
            HStack {
                Button("新規", systemImage: "plus") {
                    selected = nil
                    draft = ""
                }
                TextField("話者名", text: $draft).textFieldStyle(.roundedBorder)
                Button(selected == nil ? "追加" : "名前を変更") {
                    apply(selected.map { .rename($0, draft) } ?? .add(draft))
                }
                .disabled(name.isEmpty || selected.map { speakers[$0].name == name } == true)
            }.disabled(!ready)
            if let message { Text(message).foregroundStyle(.red) }
            HStack {
                if let index = selected {
                    Button("声だけ消す…") { confirmingReset = true }
                        .disabled(!hasVoice(speakers[index]))
                        .alert("「\(speakers[index].name)」の声の記録を消しますか？", isPresented: $confirmingReset) {
                            Button("声だけ消す", role: .destructive) { apply(.forgetVoice(index)) }
                            Button("キャンセル", role: .cancel) {}
                        } message: {
                            Text("名前は候補に残ります。声の記録は元に戻せません。")
                        }
                    Button("話者を削除…", role: .destructive) { confirmingDelete = true }
                        .alert("「\(speakers[index].name)」を削除しますか？", isPresented: $confirmingDelete) {
                            Button("削除", role: .destructive) { apply(.delete(index)) }
                            Button("キャンセル", role: .cancel) {}
                        } message: {
                            Text("名前と声の記録が消えます。「自分の登録名」が同じ場合は、その設定も空になります。この操作は元に戻せません。")
                        }
                }
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 520, height: 440)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .task { await reload() }
    }

    private var name: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func hasVoice(_ speaker: KnownVoice) -> Bool {
        !speaker.embeddings.isEmpty || speaker.average != nil
    }

    private func reload() async {
        busy = true
        defer { busy = false }
        selected = nil
        draft = ""
        do {
            speakers = try await store.load()
            ready = true
            message = nil
        } catch {
            ready = false
            speakers = []
            message = "speakers.json を読み込めません。ファイルを確認してください。"
        }
    }

    private func apply(_ edit: SpeakerStore.Edit) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let updated = try await store.edit(edit, snapshot: speakers)
                let own = settings.ownName.trimmingCharacters(in: .whitespacesAndNewlines)
                switch edit {
                case .rename(let index, _) where speakers[index].name == own:
                    settings.ownName = updated[index].name
                case .delete(let index) where speakers[index].name == own:
                    settings.ownName = ""
                default: break
                }
                selected = nil
                draft = ""
                speakers = updated
                message = nil
            } catch let error as SpeakerStore.EditError {
                message = error.errorDescription
            } catch {
                message = "話者を保存できません。speakers.json の読み書きを確認してください。"
            }
        }
    }
}
