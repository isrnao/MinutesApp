import MinutesCore
import MinutesPipeline
import SwiftUI

/// 保存した会議の一覧と、選んだ会議の議事録・録音。
struct LibraryView: View {
    @Bindable var library: LibraryModel

    var body: some View {
        NavigationSplitView(columnVisibility: columns) {
            LibrarySidebar(library: library)
                .navigationSplitViewColumnWidth(min: 210, ideal: 250, max: 420)
        } detail: {
            LibraryDetail(library: library)
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var columns: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { library.showsSidebar ? .all : .detailOnly },
            set: { visibility in
                let shows = visibility != .detailOnly
                if shows != library.showsSidebar { library.showsSidebar = shows }
            })
    }
}

// MARK: - 一覧

private struct LibrarySidebar: View {
    @Bindable var library: LibraryModel
    @FocusState private var isFocused: Bool

    var body: some View {
        List(selection: $library.selection) {
            ForEach(library.meetings) { meeting in
                MeetingRow(meeting: meeting, isProcessing: library.protection.isProcessing(meeting))
                    .listRowSeparator(.visible)
            }
        }
        .listStyle(.sidebar)
        .focused($isFocused)
        .onChange(of: library.listFocusRequest, initial: true) { _, request in if request > 0 { isFocused = true } }
        .overlay { placeholder }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if library.listing == .ready || library.listing == .loading { LibraryFooter(library: library) }
        }
        .toolbar {
            // 一覧を閉じても項目は残るので、いっしょに隠す。
            ToolbarItem {
                if library.showsSidebar { orderMenu }
            }
        }
    }

    private var orderMenu: some View {
        Menu {
            Picker("並び順", selection: $library.order) {
                Text("新しい順").tag(MeetingOrder.newest)
                Text("録音の大きい順").tag(MeetingOrder.largestRecording)
            }
            .pickerStyle(.inline)
            Divider()
            Button("一覧を更新") { Task { await library.refresh() } }
                .keyboardShortcut("r")
        } label: {
            Label("並び順", systemImage: "arrow.up.arrow.down")
        }
        .help("並び順と更新")
    }

    @ViewBuilder private var placeholder: some View {
        switch library.listing {
        case .idle: EmptyView()
        case .loading: ProgressView().controlSize(.small).accessibilityLabel("一覧を読み込み中")
        case .ready:
            if library.meetings.isEmpty {
                Text("会議はありません").placeholder()
            }
        case .notChosen:
            VStack(spacing: 10) {
                Text("保存先が未設定です").placeholder()
                Button("保存先を設定…") { library.openSettings() }
            }
        case .failed(let problem):
            VStack(spacing: 10) {
                Text(problem.message).placeholder()
                Button("再読み込み") { Task { await library.refresh() } }
                Button("保存先を設定…") { library.openSettings() }
            }
        }
    }
}

extension View {
    fileprivate func placeholder() -> some View {
        multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 16)
    }
}

extension LibraryProblem {
    fileprivate var message: String {
        switch self {
        case .missing: "保存先が見つかりません。ディスクが外れているか、フォルダが移動しています。"
        case .noPermission: "保存先を開く権限がありません。設定で保存先を選び直してください。"
        case .unreadable: "保存先を読めませんでした。"
        }
    }
}

private struct MeetingRow: View {
    let meeting: SavedMeeting
    let isProcessing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(meeting.title).lineLimit(1).truncationMode(.tail)
            // 日時と大きさは省略しない。入らなければ、様子の方を次の行に送る。
            ViewThatFits(in: .horizontal) {
                facts(state: state)
                VStack(alignment: .leading, spacing: 2) {
                    facts(state: nil)
                    if let state { Text(state) }
                }
                facts(state: nil)
            }
            .lineLimit(1)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .help(meeting.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LibraryText.spokenRow(meeting, isProcessing: isProcessing))
    }

    private var state: String? { LibraryText.state(of: meeting, isProcessing: isProcessing) }

    private func facts(state: String?) -> some View {
        HStack(spacing: 5) {
            Text(LibraryText.date(meeting.start))
            Spacer(minLength: 4)
            if let state { Text(state) }
            if !meeting.recordings.isEmpty { Text(size).monospacedDigit() }
        }
    }

    private var size: String {
        let total = meeting.recordingTotal
        return total.unknown > 0 && total.unknown < total.files
            ? LibraryText.bytes(total.bytes) + "＋不明" : LibraryText.total(total)
    }
}

/// 一覧の下に、件数と録音の合計をいつも出す。押すと内訳を開く。
private struct LibraryFooter: View {
    let library: LibraryModel
    @State private var showsDetails = false

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                showsDetails.toggle()
            } label: {
                HStack {
                    Text(summary).monospacedDigit().multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    Image(systemName: "info.circle").accessibilityHidden(true)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(library.listing != .ready)
            .help("保存先と容量の内訳")
            .popover(isPresented: $showsDetails, arrowEdge: .trailing) { StorageDetails(library: library) }
        }
        .background(.bar)
    }

    private var summary: String {
        guard library.listing == .ready else { return "計算中…" }
        return "全\(library.meetings.count)件　録音 \(LibraryText.total(library.snapshot.recordings))"
    }
}

private struct StorageDetails: View {
    let library: LibraryModel

    var body: some View {
        let snapshot = library.snapshot
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("保存先")
                Text(library.root?.lastPathComponent ?? "未設定")
                    .lineLimit(1).truncationMode(.middle)
                    .help(library.root?.path ?? "")
                Spacer()
                Button("Finderに表示") { library.revealFolder() }.controlSize(.small)
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                row("録音", snapshot.recordings)
                row("議事録", snapshot.minutes)
                row("文字起こし", snapshot.transcripts)
                row("管理情報", snapshot.metadata)
                Divider()
                row("合計", snapshot.total).fontWeight(.semibold)
            }
            VStack(alignment: .leading, spacing: 4) {
                if snapshot.unrecognized > 0 {
                    Text("名前の形式が異なる\(snapshot.unrecognized)件は、一覧と合計に含まれていません。")
                }
                Text("ゴミ箱を空にして増える空き容量とは、異なる場合があります。")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 320)
    }

    private func row(_ title: String, _ total: ByteTotal) -> some View {
        GridRow {
            Text(title)
            Text("\(total.files)件").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(LibraryText.total(total)).gridColumnAlignment(.trailing)
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 選んだ会議

private struct LibraryDetail: View {
    let library: LibraryModel

    var body: some View {
        VStack(spacing: 0) {
            if let message = library.message {
                MessageBanner(library: library, message: message)
                Divider()
            }
            if library.isFromPreviousFolder {
                Label("別の保存先の会議です（閲覧のみ）", systemImage: "folder.badge.questionmark")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                Divider()
            }
            if library.meeting?.recordings.isEmpty == false {
                PlaybackBar(library: library)
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // 中身の最小の大きさを外へ伝えない。伝えると、案内や再生の行が出入りしたときに、
        // SwiftUI がウインドウを広げる（`sizingOptions` を空にしても止まらない。macOS 27 で確認）。
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        .navigationTitle(library.title)
        .navigationSubtitle(library.meeting.map { LibraryText.date($0.start) } ?? "")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if library.hasSelection { MoreMenu(library: library) }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if case .text(let document) = library.document {
            PreviewText(
                document: document, canJump: library.playback.canJump && !library.isTrashing,
                jump: { library.playback.jump(toMeetingTime: Double($0)) }, focusRequest: library.textFocusRequest)
        } else {
            // 低いウインドウでは中身をスクロールさせる。スクロールしない中身を直に置くと、
            // ツールバーの分だけ画面の全体が下へはみ出し、一覧の下端が隠れる（macOS 27 で確認）。
            GeometryReader { proxy in
                ScrollView {
                    status.frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
            }
        }
    }

    /// 本文を出せないときの中身。
    @ViewBuilder private var status: some View {
        switch library.document {
        case .text: EmptyView()
        case .none:
            if library.showsSidebar, library.listing == .ready, !library.meetings.isEmpty {
                Text("会議を選択してください").placeholder()
            } else {
                Color.clear
            }
        case .loading: ProgressView().controlSize(.small).accessibilityLabel("議事録を読み込み中")
        case .audioOnly:
            VStack(spacing: 14) {
                Text("議事録はありません").font(.headline)
                Button("Finderに表示") { library.revealInFinder() }
            }
            .padding(20)
        case .failed(let problem):
            VStack(spacing: 12) {
                Label("表示できません", systemImage: "exclamationmark.triangle").font(.headline)
                Text(problem.message).placeholder()
                HStack {
                    Button("再試行") { library.reread() }
                    Button("Finderに表示") { library.revealInFinder() }
                }
            }
            .padding(20)
        }
    }
}

private struct MessageBanner: View {
    let library: LibraryModel
    let message: LibraryModel.Message

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            // 問題があるときだけ印を付ける。
            if message.isProblem {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            }
            Text(message.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if !message.reveals.isEmpty {
                Button("Finderに表示") { library.revealInFinder(message.reveals) }
            }
            Button {
                library.dismissMessage()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("閉じる")
            .accessibilityLabel("閉じる")
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
        .onChange(of: message, initial: true) { AccessibilityNotification.Announcement(message.text).post() }
    }
}

/// 選んだ会議の操作。移すものを項目の名前に書き、押せないときは理由を添える。
private struct MoreMenu: View {
    let library: LibraryModel

    var body: some View {
        Menu {
            Button("既定のアプリで開く") { library.openExternally() }
                .disabled(library.meeting?.document == nil && library.meeting != nil)
            Button("Finderに表示") { library.revealInFinder() }
            Divider()
            trash(.recordings)
            trash(.meeting)
        } label: {
            Label("その他", systemImage: "ellipsis.circle")
        }
        .help("その他の操作")
    }

    @ViewBuilder private func trash(_ kind: TrashKind) -> some View {
        let refusal = library.refusal(for: kind)
        Button(kind.menuTitle, role: .destructive) { Task { await library.trash(kind) } }
            .disabled(refusal != nil || library.isTrashing)
        if let refusal { Text(refusal.reason(kind)) }
    }
}

/// ゴミ箱へ移す前の確認に出す、移すものと残るもの。
struct TrashContents: View {
    let items: [TrashPlan.Item]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(items, id: \.name) { item in
                GridRow {
                    Text(item.name).frame(maxWidth: .infinity, alignment: .leading)
                    Text(item.size).monospacedDigit().foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    if item.isMoving {
                        Label("移す", systemImage: "trash").labelStyle(.titleAndIcon).foregroundStyle(.red)
                    } else {
                        Text("残る").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.callout)
        // 確認の画面の、文章の幅。
        .frame(width: 216)
    }
}
