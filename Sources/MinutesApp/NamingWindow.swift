import AppKit
import MinutesCore
import MinutesPipeline
import SwiftUI

/// 名前付けの画面。Dock のアイコンが無いので、出すときは前に持ってきて、ほかのウィンドウの後ろに隠れて忘れられないようにする。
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
        window.title = "話者の名前付け"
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
    /// 覚えている人の名前（候補に無い人を「ほかの名前」から選ぶ）。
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
            Text("会議の話者に名前を付けてください。空欄の人はラベルのまま議事録に出ます。")
                .font(.callout)
            Text("まわりの席の声など、議事録に入れない話者は「外す」に印を付けてください。24 時間たつと、照合の結果のまま自動で確定します（声は覚えず、外す印も付けません）。")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                Form {
                    ForEach(labels, id: \.self) { label in
                        LabeledContent {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    playButton(for: label)
                                    TextField("名前", text: binding(for: label))
                                        .disabled(excluded.contains(label))
                                    Toggle("外す", isOn: exclusionBinding(for: label))
                                        .toggleStyle(.checkbox)
                                        .help("この話者の行を議事録と文字起こしから外し、声も覚えない")
                                }
                                candidateLabels(for: label)
                            }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(label)
                                Text(detail(for: label)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            HStack {
                Button("確かめずに進める") { onDone(enteredNames(), false, excluded) }
                    .help("欄の名前を議事録に使い、声は覚えない")
                Spacer()
                Button("確定して声を覚える") { onDone(enteredNames(), true, excluded) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 520, idealWidth: 600, minHeight: 380)
        .task {
            knownNames = await loadKnownNames()
            candidates = Self.candidates(for: job, mentioned: mentioned, known: knownNames)
        }
    }

    /// 照合で名前が決まらなかった話者の、候補の名前。押すと欄に入り、もう一度押すと空に戻る。
    /// 押し間違えても選び直せるよう、欄に名前が入っても消さない。
    @ViewBuilder
    private func candidateLabels(for label: String) -> some View {
        if let candidates = candidates[label] {
            let others = knownNames.filter { !candidates.contains($0) }
            if !candidates.isEmpty || !others.isEmpty {
                FlowLayout {
                    ForEach(candidates, id: \.self) { name in
                        Toggle(name, isOn: candidateBinding(name, for: label))
                            .toggleStyle(.button)
                            .lineLimit(1)
                    }
                    if !others.isEmpty {
                        Menu("ほかの名前") {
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
        }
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
        }
        .buttonStyle(.borderless)
        .disabled(source == nil || player.isRecording)
        .help(
            player.isRecording
                ? "録音中は試聴できません" : source == nil ? "試聴できる区間がありません" : "この話者の声を試聴する")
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
        let time = "話した時間 \(Int(job.naming?.speakingTimes[label] ?? 0)) 秒"
        // 名前が決まらなかった話者の候補は、欄の下のラベルで見せる。
        if let candidates = candidates[label] { return candidates.isEmpty ? time + "・候補なし" : time }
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
