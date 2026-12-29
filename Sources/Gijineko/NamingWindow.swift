import AppKit
import MinutesCore
import MinutesPipeline
import SwiftUI

/// 話者の確認の画面。Dock のアイコンが無いので、出すときは前に持ってきて、ほかのウィンドウの後ろに隠れて忘れられないようにする。
/// AppKit のウィンドウで持つのは、メニューバーだけのアプリでも確実に前に出すため。
final class NamingWindowController {
    private var window: NSWindow?
    let player = SnippetPlayer()

    func show(_ job: AnalyzedJob, model: AppModel) {
        player.stop()
        let speakers = model.speakers
        // 覚えた声が読めないときは、候補が減るだけにする（声を覚えるときに、あらためて失敗として扱う）。
        let view = NamingView(
            job: job, player: player,
            loadKnownNames: { (try? await speakers.load())?.selectableNames ?? [] },
            onDone: { [weak self, weak model] names, confirmed, excluded in
                model?.resolveNames(job, names: names, confirmed: confirmed, excluded: excluded)
                self?.close()
                // 次に待っているものがあれば続けて出す。
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    model?.showPendingNaming()
                }
            })
        let window =
            self.window
            ?? NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 440), styleMask: [.titled, .closable, .resizable],
                backing: .buffered, defer: false)
        window.title = "話者の確認"
        window.isReleasedWhenClosed = false
        let content = NSHostingController(rootView: view)
        // 話者の一覧はスクロールするので、そのままでは最小の高さで開く。一覧が収まる高さ（上限あり）で開く。
        content.sizingOptions = [.minSize, .preferredContentSize]
        content.view.layoutSubtreeIfNeeded()
        let ideal = content.preferredContentSize
        content.sizingOptions = [.minSize]
        window.contentViewController = content
        window.setContentSize(NSSize(width: ideal.width, height: min(ideal.height, 640)))
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func close() {
        player.stop()
        window?.close()
    }
}

struct NamingView: View {
    let job: AnalyzedJob
    let player: SnippetPlayer
    // @MainActor を明示する。省くと Swift 6.2 の型の表記を macOS 14 が読めず、画面を出すときに落ちる。
    let loadKnownNames: @MainActor () async -> [String]
    let onDone: ([String: String], Bool, Set<String>) -> Void
    @State private var names: [String: String] = [:]
    /// 覚えている人の名前（候補に無い人を「登録済みの名前」から選ぶ）。
    @State private var knownNames: [String] = []
    /// 照合で名前が決まらなかったラベルごとの、候補の名前。覚えている名前を読んだら作り直す。
    @State private var candidates: [String: [String]]
    private let mentioned: [String]
    /// 議事録から外すラベル。自分の声を覚えていれば、マイク側で自分の声に当たらない話者に、はじめから印を付けておく。
    @State private var excluded: Set<String> = []

    init(
        job: AnalyzedJob, player: SnippetPlayer, loadKnownNames: @escaping @MainActor () async -> [String],
        onDone: @escaping ([String: String], Bool, Set<String>) -> Void
    ) {
        self.job = job
        self.player = player
        self.loadKnownNames = loadKnownNames
        self.onDone = onDone
        let mentioned = NameSuggestions.mentionedNames(in: job.segments)
        self.mentioned = mentioned
        _candidates = State(initialValue: Self.candidates(for: job, mentioned: mentioned, known: []))
        // 照合で分かった名前を入れた状態で出す。当たらなかった人は空欄。
        let initial = job.naming.map { request in
            Dictionary(
                uniqueKeysWithValues: request.labels.map { label in
                    (label, request.matches[label]?.isMatched == true ? request.matches[label]?.assignedName ?? "" : "")
                })
        }
        _names = State(initialValue: initial ?? [:])
        _excluded = State(initialValue: job.naming?.suggestedExclusions ?? [])
    }

    private var labels: [String] { job.naming?.labels ?? [] }

    private static func candidates(for job: AnalyzedJob, mentioned: [String], known: [String]) -> [String: [String]] {
        guard let naming = job.naming else { return [:] }
        return NameSuggestions.candidates(for: naming, mentioned: mentioned, known: known)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(labels, id: \.self) { label in
                        if label != labels.first { Divider() }
                        row(for: label).padding(.vertical, 10)
                    }
                }
            }
            Divider()
            SettingNote("24時間操作しないと、照合結果のまま自動で確定します。声の登録と除外は行いません。")
            HStack {
                Spacer()
                Button("声を登録せずに議事録を作成") { onDone(enteredNames(), false, excluded) }
                Button("声を登録して議事録を作成") { onDone(enteredNames(), true, excluded) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 560, idealWidth: 620, minHeight: 380)
        .task {
            knownNames = await loadKnownNames()
            candidates = Self.candidates(for: job, mentioned: mentioned, known: knownNames)
        }
    }

    private func row(for label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                Text(detail(for: label)).font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 130, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    playButton(for: label)
                    // 空欄なら議事録に出るラベルを、欄の中に薄く見せる。
                    TextField("名前", text: binding(for: label), prompt: Text(label))
                        .textFieldStyle(.roundedBorder)
                        .disabled(excluded.contains(label))
                    Toggle("議事録から除外", isOn: exclusionBinding(for: label))
                        .toggleStyle(.checkbox)
                        .fixedSize()
                        .help("議事録と文字起こしに発言を載せず、声も登録しません")
                }
                // 登録済みの名前を読み終えても行の高さが変わらないよう、先に場所を空けておく。
                if let candidates = candidates[label] {
                    // 再生のボタンの分だけ下げ、名前の欄と左端をそろえる。
                    candidateLabels(candidates, for: label)
                        .frame(minHeight: 22, alignment: .leading)
                        .padding(.leading, 30)
                }
            }
        }
    }

    /// 照合で名前が決まらなかった話者の、候補の名前。押すと欄に入り、もう一度押すと空に戻る。
    /// 押し間違えても選び直せるよう、欄に名前が入っても消さない。
    private func candidateLabels(_ candidates: [String], for label: String) -> some View {
        let others = knownNames.filter { !candidates.contains($0) }
        return FlowLayout {
            ForEach(candidates, id: \.self) { name in
                Toggle(name, isOn: candidateBinding(name, for: label))
                    .toggleStyle(.button)
                    .lineLimit(1)
            }
            if !others.isEmpty {
                Menu("登録済みの名前") {
                    ForEach(others, id: \.self) { name in
                        Button(name) { names[label] = name }
                    }
                }
                .fixedSize()
            }
        }
        .controlSize(.small)
        .disabled(excluded.contains(label))
    }

    private func candidateBinding(_ name: String, for label: String) -> Binding<Bool> {
        Binding(get: { names[label] == name }, set: { names[label] = $0 ? name : "" })
    }

    /// 試聴のボタン。その話者の、ほかの声が混ざりにくい区間を再生する。もう一度押すと止める。
    @ViewBuilder
    private func playButton(for label: String) -> some View {
        let source = job.sampleSource(for: label)
        Button {
            if let source { player.toggle(label: label, source: source) }
        } label: {
            Image(systemName: player.playingLabel == label ? "stop.circle.fill" : "play.circle")
                .imageScale(.large)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .disabled(source == nil || player.isRecording)
        .help(
            player.isRecording
                ? "録音中は試聴できません" : source == nil ? "試聴できる区間がありません" : "声を試聴")
    }

    private func exclusionBinding(for label: String) -> Binding<Bool> {
        Binding(
            get: { excluded.contains(label) },
            set: { on in
                if on { excluded.insert(label) } else { excluded.remove(label) }
            })
    }

    private func binding(for label: String) -> Binding<String> {
        Binding(get: { names[label] ?? "" }, set: { names[label] = $0 })
    }

    private func detail(for label: String) -> String {
        let time = "発話 " + LibraryText.spoken(job.naming?.speakingTimes[label] ?? 0)
        // 名前が決まらなかった話者の候補は、欄の下のラベルで見せる。
        if candidates[label] != nil { return time }
        return time + (job.naming?.matches[label]?.topCandidates.first.map { "・候補: \($0.name)" } ?? "")
    }

    /// 欄に入っている名前。空の欄はラベルのまま。
    private func enteredNames() -> [String: String] {
        Dictionary(
            uniqueKeysWithValues: labels.map { label in
                let name = (names[label] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return (label, name.isEmpty ? label : name)
            })
    }
}
