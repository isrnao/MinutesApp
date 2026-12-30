import Foundation
import MinutesCore
import MinutesPipeline

/// 「議事録と録音」の画面に出す文。
enum LibraryText {
    private static let locale = Locale(identifier: "ja_JP")

    static func bytes(_ count: Int64) -> String {
        // 単位の書き方を Finder とそろえる。
        count.formatted(.byteCount(style: .file, spellsOutZero: false).locale(locale))
            .replacingOccurrences(of: "kB", with: "KB")
    }

    /// 調べられなかったものがあるときは、分かった分だけの合計だと伝える。
    static func total(_ total: ByteTotal) -> String {
        if total.unknown == 0 { return bytes(total.bytes) }
        if total.unknown == total.files { return "不明" }
        return "確認済み \(bytes(total.bytes))＋未確認 \(total.unknown)件"
    }

    /// 年は、今年でないときだけ付ける。
    static func date(_ date: Date, now: Date = Date(), timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).month().day().hour()
            .minute()
        if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
        return date.formatted(style)
    }

    /// `12:30`。1 時間以上の録音では、位置と総時間の両方に時を付ける。
    static func clock(_ seconds: Double, long: Bool) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0))
        let (minutes, rest) = (total / 60, total % 60)
        return long
            ? String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, rest)
            : String(format: "%02d:%02d", minutes, rest)
    }

    /// 読み上げ用。`1時間2分3秒`。
    static func spoken(_ seconds: Double) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0))
        let parts = [(total / 3600, "時間"), (total / 60 % 60, "分"), (total % 60, "秒")].filter { $0.0 > 0 }
        return parts.isEmpty ? "0秒" : parts.map { "\($0.0)\($0.1)" }.joined()
    }

    /// 一覧の行に添える、いつもと違うところ。
    static func state(of meeting: SavedMeeting, isProcessing: Bool) -> String? {
        if isProcessing { return "作成中" }
        let recordings = !meeting.recordings.isEmpty
        if meeting.files[.minutes] != nil { return recordings ? nil : "録音なし" }
        return meeting.files[.transcript] != nil ? "文字起こしのみ" : "録音のみ"
    }

    /// 一覧の行の読み上げ。会議名、日付、保存内容、容量の順。
    static func spokenRow(_ meeting: SavedMeeting, isProcessing: Bool) -> String {
        var contents: [String] = []
        if meeting.files[.minutes] != nil { contents.append("議事録") }
        if meeting.files[.transcript] != nil { contents.append("文字起こし") }
        if !meeting.recordings.isEmpty { contents.append("録音") }
        var parts = [meeting.title, date(meeting.start), contents.joined(separator: "と") + "あり"]
        if !meeting.recordings.isEmpty { parts.append("録音 " + total(meeting.recordingTotal)) }
        if isProcessing { parts.append("作成中") }
        return parts.joined(separator: "、")
    }
}

nonisolated extension RecordingTrack {
    var label: String {
        switch self {
        case .mix: "ミックス"
        case .app: "アプリ音声"
        case .mic: "マイク"
        }
    }
}

nonisolated extension MeetingFileKind {
    var label: String {
        switch self {
        case .minutes: "議事録"
        case .transcript: "文字起こし"
        case .appAudio: RecordingTrack.app.label
        case .micAudio: RecordingTrack.mic.label
        case .mixAudio: RecordingTrack.mix.label
        case .metadata: "管理情報"
        }
    }
}

nonisolated extension TrashKind {
    var label: String {
        switch self {
        case .recordings: "録音"
        case .meeting: "議事録"
        }
    }

    var menuTitle: String {
        switch self {
        case .recordings: "録音だけをゴミ箱に移す…"
        case .meeting: "議事録をゴミ箱に移す…"
        }
    }

    /// 実際に移すものの呼び名。`議事録と録音` など。
    func summary(of files: [MeetingFileKind]) -> String {
        if self == .recordings { return "録音だけ" }
        let document = [MeetingFileKind.minutes, .transcript].first(where: files.contains)?.label
        let recordings = files.contains(where: \.isRecording) ? "録音" : nil
        return [document, recordings].compactMap(\.self).joined(separator: "と")
    }
}

nonisolated extension TrashRefusal {
    /// メニューの、押せない項目に添える理由。
    func reason(_ kind: TrashKind) -> String {
        switch self {
        case .nothing: "\(kind.label)はありません"
        case .processing: "処理が終わるまで移せません"
        case .unknownState: "処理の状態を確認できないため移せません"
        case .changed: "ファイルが変わったため中止しました"
        case .notRegular: "リンクなど、通常のファイルではないため移せません"
        case .unverifiedOrigin: "このアプリが保存したファイルか確認できないため移せません"
        case .busy: "ほかの処理が保存先を使っています"
        case .folderUnavailable: "今の保存先の会議ではないため移せません"
        case .noPermission: "ファイルを移す権限がありません"
        case .unsupported: "この場所ではゴミ箱を使えません"
        case .failed: "ゴミ箱に移せませんでした"
        }
    }

    /// 何も移さなかったとき。
    func message(_ kind: TrashKind) -> LibraryModel.Message {
        var text = "\(kind.label)は移していません。"
        text += (self == .folderUnavailable ? "保存先を使えません" : reason(kind)) + "。"
        var reveals: [MeetingFileKind] = []
        switch self {
        case .busy: text += "少し待ってから、もう一度お試しください。"
        case .changed: text += "一覧を更新して、もう一度確認してください。"
        case .unverifiedOrigin, .notRegular, .noPermission, .unsupported, .failed:
            text += "Finderで確認してください。"
            reveals = kind.files
        case .nothing, .processing, .unknownState, .folderUnavailable: break
        }
        return LibraryModel.Message(text: text, isProblem: true, reveals: reveals)
    }
}

extension TrashOutcome {
    func message(for meeting: SavedMeeting) -> LibraryModel.Message {
        guard let failure else {
            let summary = kind == .recordings ? kind.label : kind.summary(of: moved)
            return .init(text: "「\(meeting.title)」の\(summary)をゴミ箱に移しました。")
        }
        guard !moved.isEmpty else { return failure.message(kind) }
        let left = requested.filter { !moved.contains($0) }
        let names = left.map { $0 == .micAudio ? "マイク音声" : $0.label }.joined(separator: "、")
        return .init(
            text: "\(requested.count)ファイル中\(moved.count)件を移しました。\(names)は残っています（\(failure.reason(kind))）。",
            isProblem: true, reveals: left)
    }
}

extension TrashPlan {
    /// 録音も一緒に移ることを、見出しで伝える。
    var question: String {
        "「\(meeting.title)」の\(kind.summary(of: files.map(\.kind)))をゴミ箱に移しますか？"
    }

    var details: String {
        var lines = ["\(LibraryText.date(meeting.start))　\(LibraryText.total(total))"]
        if kind == .meeting { lines.append("一覧からも消えます。") }
        lines.append("ゴミ箱を空にするまで、Macの空き容量は増えません。")
        if isSynced { lines.append("同期しているフォルダのため、ほかの機器からもなくなる場合があります。") }
        return lines.joined(separator: "\n")
    }

    struct Item: Equatable {
        let name: String
        let size: String
        let isMoving: Bool
    }

    /// 確認の時点で実際にあるもの。読む順に並べ、録音は 1 行にまとめる。
    var items: [Item] {
        let groups: [[MeetingFileKind]] = [[.minutes], [.transcript], MeetingFileKind.recordings, [.metadata]]
        return groups.compactMap { group in
            let found = group.compactMap { meeting.files[$0] }
            guard let first = found.first else { return nil }
            return Item(
                name: first.kind.isRecording ? "録音（\(found.count)件）" : first.kind.label,
                size: LibraryText.total(found.reduce(into: ByteTotal()) { $0.add($1) }),
                isMoving: files.contains { $0.kind == first.kind })
        }
    }
}
