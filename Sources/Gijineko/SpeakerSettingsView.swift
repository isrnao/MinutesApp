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
    @State private var confirming: Removal?

    /// 確かめてから消すもの。画面の上に確認の画面を重ねず、操作の段の中で確かめる。
    private enum Removal { case voice, speaker }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("登録済みの話者").font(.title2.bold())
                Spacer()
                Button("再読み込み", systemImage: "arrow.clockwise") { Task { await reload() } }
                    .labelStyle(.iconOnly)
                    .help("再読み込み")
            }
            List(selection: $selected) {
                ForEach(Array(speakers.enumerated()), id: \.offset) { index, speaker in
                    if !speaker.isSynthetic {
                        HStack {
                            Text(speaker.name).lineLimit(1)
                            Spacer()
                            // 声を登録済みなら何も付けない。
                            if !hasVoice(speaker) {
                                Text("声は未登録").foregroundStyle(.secondary)
                            } else if !speaker.hasCurrentVoice {
                                AttentionValue("声の再登録が必要")
                            }
                        }
                        .listRowSeparator(.visible)
                        .tag(index)
                    }
                }
            }
            .disabled(confirming != nil)
            .overlay {
                if ready && speakers.allSatisfy(\.isSynthetic) {
                    Text("登録済みの話者はいません").foregroundStyle(.secondary)
                }
            }
            .onChange(of: selected) { _, index in draft = index.map { speakers[$0].name } ?? "" }
            HStack {
                TextField("話者名", text: $draft).textFieldStyle(.roundedBorder)
                Button(selected == nil ? "話者を追加" : "名前を変更") {
                    apply(selected.map { .rename($0, draft) } ?? .add(draft))
                }
                .disabled(name.isEmpty || selected.map { speakers[$0].name == name } == true)
                Button("新しい話者") { selected = nil }
                    .disabled(selected == nil)
            }
            .disabled(!ready || confirming != nil)
            // 出ていないときも場所を空けておき、一覧の高さを変えない。
            Text(message ?? " ").foregroundStyle(.red).lineLimit(2, reservesSpace: true).font(.callout)
            Divider()
            actions.frame(height: 52)
        }
        .padding(20).frame(width: 520, height: 480)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .task { await reload() }
    }

    /// 選んだ話者の操作。確認も同じ場所に出す。
    @ViewBuilder private var actions: some View {
        if let confirming, let index = selected {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    // 長い名前で注意が隠れないよう、名前の行と分ける。
                    Text(question(confirming, speakers[index])).lineLimit(1).truncationMode(.middle)
                    Text(warning(confirming, speakers[index])).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("キャンセル") { self.confirming = nil }.keyboardShortcut(.cancelAction)
                Button(confirming == .voice ? "声を削除" : "話者を削除", role: .destructive) {
                    self.confirming = nil
                    apply(confirming == .voice ? .forgetVoice(index) : .delete(index))
                }
                .tint(.red)
            }
        } else {
            HStack {
                Button("声を削除…") { confirming = .voice }
                    .disabled(selected.map { !hasVoice(speakers[$0]) } ?? true)
                Button("話者を削除…") { confirming = .speaker }
                    .disabled(selected == nil)
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
    }

    private func question(_ removal: Removal, _ speaker: KnownVoice) -> String {
        removal == .voice ? "「\(speaker.name)」の声を削除しますか？" : "「\(speaker.name)」を削除しますか？"
    }

    private func warning(_ removal: Removal, _ speaker: KnownVoice) -> String {
        guard removal == .speaker else { return "元に戻せません。名前は残ります。" }
        let own = speaker.name == settings.ownName.trimmingCharacters(in: .whitespacesAndNewlines)
        return "名前と声を削除します。元に戻せません。" + (own ? "\n「自分の名前」も未設定になります。" : "")
    }

    private var name: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func hasVoice(_ speaker: KnownVoice) -> Bool {
        !speaker.embeddings.isEmpty || speaker.average != nil
    }

    private func reload() async {
        busy = true
        defer { busy = false }
        confirming = nil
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
