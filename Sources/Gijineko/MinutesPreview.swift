import AppKit
import MinutesCore
import MinutesPipeline

/// 議事録の文から、画面に出す文書を作る。長い会議でも画面を止めないよう、読み込みから書式付けまでメインの外で行う。
/// 文字起こしは長く、発言中の記号にも意味があるので、Markdown として解析しない。
nonisolated struct MinutesPreview {
    /// 議事録の無い会議で、残っている文字起こしだけを開いたときは nil。
    private let body: AttributedString?
    private let transcript: String?
    /// 文字起こしの行頭の時刻（`transcript` の中の位置）。
    private let timestamps: [TranscriptTimestamp]

    init(_ text: String) {
        let separator = OutputFolder.transcriptSeparator(in: text)
        let markdown = String(text[..<(separator?.lowerBound ?? text.endIndex)])
        body = (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
        transcript = separator.map { String(text[$0.upperBound...]) }
        timestamps = transcript.map(TranscriptTimestamp.all) ?? []
    }

    init(transcript: String) {
        body = nil
        self.transcript = transcript
        timestamps = TranscriptTimestamp.all(in: transcript)
    }

    @concurrent static func read(_ url: URL, as kind: MeetingFileKind = .minutes) async -> PreviewDocument? {
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        return (kind == .transcript ? Self(transcript: text) : Self(text)).document()
    }

    /// 表示する文と、押すと録音のその時刻へ移る所の対応表。
    func document() -> PreviewDocument {
        let text = render()
        // 文字起こしは、必ず文の最後に置く。
        let offset = text.length - (transcript.map { ($0 as NSString).length } ?? 0)
        return PreviewDocument(
            text: text,
            timestamps: timestamps.map {
                TranscriptTimestamp(
                    range: NSRange(location: $0.range.location + offset, length: $0.range.length), seconds: $0.seconds)
            })
    }

    /// 表示に必要な書式だけを写す。リンク先や画像を開かない。
    func render() -> NSAttributedString {
        let result = NSMutableAttributedString()
        var table: PreviewTable?
        let body = body ?? AttributedString()
        for (intent, range) in body.runs[\.presentationIntent] {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            style.paragraphSpacing = 6
            var size: CGFloat = 15
            var bold = false
            var code = false
            var prefix = ""
            var column: Int?
            var row = 0
            for component in intent?.components ?? [] {
                switch component.kind {
                case .header(let level):
                    size = level == 1 ? 24 : level == 2 ? 19 : 16
                    style.paragraphSpacingBefore = result.length == 0 ? 0 : 12
                    bold = true
                case .listItem(let ordinal) where prefix.isEmpty:
                    prefix = "\(ordinal).  "
                case .unorderedList where style.headIndent == 0:
                    prefix = "•  "
                    style.headIndent = 18
                case .orderedList:
                    style.headIndent = 26
                case .codeBlock:
                    code = true
                case .tableCell(let index):
                    column = index
                case .tableHeaderRow:
                    bold = true
                case .tableRow(let index):
                    row = index
                case .table(let columns):
                    if table?.id != component.identity {
                        table?.finishRow(in: result)
                        table = PreviewTable(id: component.identity, columns: columns.count)
                    }
                    size = 14
                default: break
                }
            }
            if let column, let table {
                style.textBlocks = [table.cell(row: row, column: column, in: result)]
                style.paragraphSpacing = 0
            } else {
                table?.finishRow(in: result)
                table = nil
            }

            func append(_ text: String, inline: InlinePresentationIntent = []) {
                let weight: NSFont.Weight = bold || inline.contains(.stronglyEmphasized) ? .semibold : .regular
                let font: NSFont =
                    code || inline.contains(.code)
                    ? .monospacedSystemFont(ofSize: size - 1, weight: weight)
                    : .systemFont(ofSize: size, weight: weight)
                var attributes: [NSAttributedString.Key: Any] = [
                    .paragraphStyle: style, .font: font, .foregroundColor: NSColor.labelColor,
                ]
                if inline.contains(.emphasized) { attributes[.obliqueness] = 0.15 }
                if inline.contains(.strikethrough) {
                    attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
                result.append(NSAttributedString(string: text, attributes: attributes))
            }
            if !prefix.isEmpty { append(prefix) }
            for (inline, part) in body[range].runs[\.inlinePresentationIntent] {
                let flags = inline ?? []
                let lineBreak = !flags.isDisjoint(with: [.softBreak, .lineBreak])
                append(lineBreak ? "\n" : String(body[part].characters), inline: flags)
            }
            append("\n")
        }
        table?.finishRow(in: result)
        if let transcript {
            result.append(
                NSAttributedString(
                    string: self.body == nil ? "文字起こし\n\n" : "\n文字起こし全文\n\n",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 19, weight: .semibold), .foregroundColor: NSColor.labelColor,
                    ]))
            result.append(
                NSAttributedString(
                    string: transcript,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor,
                    ]))
        }
        return result
    }
}

/// Markdown 解析で空欄は省略される。テキストビューで列が詰まらないように空の段落を補う。
nonisolated private final class PreviewTable {
    let id: Int
    private let table = NSTextTable()
    private var row = 0
    private var nextColumn = 0

    init(id: Int, columns: Int) {
        self.id = id
        table.numberOfColumns = columns
    }

    func cell(row: Int, column: Int, in result: NSMutableAttributedString) -> NSTextTableBlock {
        if self.row != row {
            finishRow(in: result)
            self.row = row
            nextColumn = 0
        }
        fill(until: column, in: result)
        nextColumn = column + 1
        return block(column)
    }

    func finishRow(in result: NSMutableAttributedString) {
        fill(until: table.numberOfColumns, in: result)
    }

    private func fill(until column: Int, in result: NSMutableAttributedString) {
        while nextColumn < column {
            let style = NSMutableParagraphStyle()
            style.textBlocks = [block(nextColumn)]
            result.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style]))
            nextColumn += 1
        }
    }

    private func block(_ column: Int) -> NSTextTableBlock {
        let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
        // 標準テンプレートのタスク表は、作業内容の列に幅を取る。
        if table.numberOfColumns == 4 { cell.setContentWidth(column == 0 ? 46 : 18, type: .percentageValueType) }
        cell.setWidth(6, type: .absoluteValueType, for: .padding)
        cell.setWidth(0.5, type: .absoluteValueType, for: .border)
        cell.setBorderColor(.separatorColor)
        if row == 0 { cell.backgroundColor = .quaternaryLabelColor }
        return cell
    }
}

/// 画面に出す 1 つの文書。同じものなら、本文を差し替えない。
nonisolated final class PreviewDocument: Sendable {
    /// `NSAttributedString` は Sendable ではないが、作り終えてからは誰も書き換えず、使うのは画面だけ。
    nonisolated(unsafe) let text: NSAttributedString
    /// 文の順。
    let timestamps: [TranscriptTimestamp]
    /// 同じ会議を読み直したもの。読んでいた位置を保つ。
    let keepsPosition: Bool

    init(text: NSAttributedString, timestamps: [TranscriptTimestamp], keepsPosition: Bool = false) {
        self.text = text
        self.timestamps = timestamps
        self.keepsPosition = keepsPosition
    }

    /// 出すときの状態に合わせた文書。本文は作り直さない。
    func keepingPosition(_ keeps: Bool) -> PreviewDocument {
        keeps == keepsPosition ? self : PreviewDocument(text: text, timestamps: timestamps, keepsPosition: keeps)
    }

    /// その文字の所にある時刻。
    func timestamp(at character: Int) -> TranscriptTimestamp? {
        guard let found = last(startingAtOrBefore: character) else { return nil }
        return NSLocationInRange(character, found.range) ? found : nil
    }

    /// その文字を含む行の頭にある時刻。
    func timestamp(onLineAt character: Int) -> TranscriptTimestamp? {
        guard character <= text.length, let found = last(startingAtOrBefore: character) else { return nil }
        let line = (text.string as NSString).lineRange(for: NSRange(location: character, length: 0))
        return found.range.location == line.location ? found : nil
    }

    private func last(startingAtOrBefore character: Int) -> TranscriptTimestamp? {
        var (low, high) = (0, timestamps.count)
        while low < high {
            let middle = (low + high) / 2
            if timestamps[middle].range.location <= character { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? timestamps[low - 1] : nil
    }
}
