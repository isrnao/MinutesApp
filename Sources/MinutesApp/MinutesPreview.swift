import AppKit
import MinutesPipeline

/// 文字起こしは長く、発言中の記号にも意味があるので、Markdown として解析しない。
struct MinutesPreview: Sendable {
    private let body: AttributedString
    private let transcript: String?

    nonisolated init(_ text: String) {
        let separator = text.range(of: OutputFolder.transcriptSeparator)
        let markdown = String(text[..<(separator?.lowerBound ?? text.endIndex)])
        body = (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
        transcript = separator.map { String(text[$0.upperBound...]) }
    }

    @concurrent static func read(_ url: URL) async -> Self? {
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        return Self(text)
    }

    /// 表示に必要な書式だけを写す。リンク先や画像を開かない。
    func render() -> NSAttributedString {
        let result = NSMutableAttributedString()
        var table: PreviewTable?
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
                    string: "\n文字起こし全文\n\n",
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
private final class PreviewTable {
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
        // 内蔵テンプレートのタスク表は、作業内容の列に幅を取る。
        if table.numberOfColumns == 4 { cell.setContentWidth(column == 0 ? 46 : 18, type: .percentageValueType) }
        cell.setWidth(6, type: .absoluteValueType, for: .padding)
        cell.setWidth(0.5, type: .absoluteValueType, for: .border)
        cell.setBorderColor(.separatorColor)
        if row == 0 { cell.backgroundColor = .quaternaryLabelColor }
        return cell
    }
}

/// 開いている間だけウインドウを持つ。別の議事録を開いたときと、閉じたときに読み込みを取り消す。
final class MinutesPreviewWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var loading: Task<Void, Never>?

    func open(_ url: URL) {
        loading?.cancel()
        loading = Task { [weak self] in
            let preview = await MinutesPreview.read(url)
            guard let self, !Task.isCancelled else { return }
            self.loading = nil
            guard let preview else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                return
            }
            self.show(preview)
        }
    }

    private func show(_ preview: MinutesPreview) {
        let window =
            self.window
            ?? NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 740, height: 640),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        if self.window == nil {
            window.title = "議事録のプレビュー"
            window.minSize = NSSize(width: 360, height: 260)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return }
        // NSTextTable のセルを横に並べるため、本文を入れる前に TextKit 1 に切り替える。
        _ = view.layoutManager
        view.isEditable = false
        view.isSelectable = true
        view.usesFindBar = true
        view.textContainerInset = NSSize(width: 26, height: 22)
        view.textStorage?.setAttributedString(preview.render())
        window.contentView = scroll
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
    }

    func windowWillClose(_ notification: Notification) {
        loading?.cancel()
        loading = nil
        window = nil
    }
}
