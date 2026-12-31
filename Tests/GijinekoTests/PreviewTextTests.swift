import AppKit
import Foundation
import MinutesCore
import MinutesPipeline
import Testing

@testable import Gijineko

@MainActor
@Suite struct PreviewTextTests {
    private let transcript = "[00:00] 𠮷野: 👩‍👩‍👧 です\n[12:30] B: [99:99] と 13:00 の話\n[1:02:03] A: 次"

    private func substring(_ document: PreviewDocument, _ range: NSRange) -> String {
        (document.text.string as NSString).substring(with: range)
    }

    @Test func timestampsPointIntoTheRenderedTranscriptOnly() {
        let markdown = "# 定例 𠮷\n\n[00:05] A: 本文の時刻\n\n| 表 | 値 |\n| --- | --- |\n| [00:07] | x |"
        let document = MinutesPreview(markdown + OutputFolder.transcriptSeparator + transcript).document()
        #expect(document.timestamps.map(\.seconds) == [0, 750, 3723])
        #expect(document.timestamps.map { substring(document, $0.range) } == ["[00:00]", "[12:30]", "[1:02:03]"])
        let second = document.timestamps[1].range
        #expect(document.timestamp(at: second.location)?.seconds == 750)
        #expect(document.timestamp(at: second.location - 1) == nil)
        #expect(document.timestamp(at: NSMaxRange(second)) == nil)
        // 行のどこにいても、行頭の時刻を引ける。
        #expect(document.timestamp(onLineAt: NSMaxRange(second) + 10)?.seconds == 750)
        #expect(document.timestamp(onLineAt: document.text.length)?.seconds == 3723)
        #expect(document.timestamp(onLineAt: 0) == nil)
        #expect(MinutesPreview(markdown).document().timestamps.isEmpty)
    }

    @Test func transcriptAloneIsLabeledAndKeptAsIs() {
        let markdownLike = "[00:00] A: # 見出しではない **そのまま**"
        let document = MinutesPreview(transcript: markdownLike).document()
        #expect(document.text.string == "文字起こし\n\n" + markdownLike)
        #expect(document.timestamps.map { substring(document, $0.range) } == ["[00:00]"])
    }

    @Test func readsTheTranscriptFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(transcript.utf8).write(to: url)
        let preview = try #require(await MinutesPreview.read(url, as: .transcript))
        #expect(preview.render().string.hasSuffix(transcript))
        #expect(preview.document().timestamps.count == 3)
    }

    private func window(_ document: PreviewDocument, width: CGFloat = 600) -> (NSWindow, PreviewScrollView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 300), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = PreviewScrollView()
        window.contentView = scroll
        scroll.show(document)
        window.layoutIfNeeded()
        return (window, scroll)
    }

    /// 時刻の色は表示だけに付け、コピーした文字には残さない。
    @Test func jumpColorsAreNotCopied() throws {
        let document = MinutesPreview(transcript: transcript).document()
        let (window, scroll) = window(document)
        defer { window.close() }
        let view = scroll.textView
        let range = document.timestamps[0].range
        view.setJumpEnabled(true)
        let layout = try #require(view.layoutManager)
        let temporary = layout.temporaryAttribute(
            .foregroundColor, atCharacterIndex: range.location, effectiveRange: nil)
        #expect(temporary as? NSColor == .linkColor)
        #expect(
            view.textStorage?.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
                != .linkColor)
        #expect(view.textStorage?.attribute(.link, at: range.location, effectiveRange: nil) == nil)
        view.selectAll(nil)
        let pasteboard = NSPasteboard(name: .init(UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        let types = view.writablePasteboardTypes
        pasteboard.declareTypes(types, owner: nil)
        #expect(view.writeSelection(to: pasteboard, types: types))
        #expect(pasteboard.string(forType: .string) == "文字起こし\n\n" + transcript)
        view.setJumpEnabled(false)
        #expect(
            layout.temporaryAttribute(.foregroundColor, atCharacterIndex: range.location, effectiveRange: nil) == nil)
        #expect(!view.isEditable)
    }

    private func press(_ characters: String, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0)
    }

    @Test func returnJumpsToTheTimeOfTheSelectedLine() throws {
        let document = MinutesPreview(transcript: transcript).document()
        let (window, scroll) = window(document)
        defer { window.close() }
        let view = scroll.textView
        var jumps: [Int] = []
        view.jump = { jumps.append($0) }
        view.setSelectedRange((document.text.string as NSString).range(of: "13:00"))
        let event = try #require(press("\r", in: window))
        view.keyDown(with: event)
        #expect(jumps.isEmpty)
        view.setJumpEnabled(true)
        view.keyDown(with: event)
        #expect(jumps == [750])
        let action = try #require(view.accessibilityCustomActions()?.last)
        #expect(action.handler?() == true)
        #expect(jumps == [750, 750])
    }

    @Test func findWorksWithoutAMenu() throws {
        let (window, scroll) = window(MinutesPreview(transcript: transcript).document())
        defer { window.close() }
        #expect(scroll.textView.usesFindBar)
        #expect(!scroll.isFindBarVisible)
        #expect(scroll.textView.performKeyEquivalent(with: try #require(press("f", modifiers: .command, in: window))))
        #expect(scroll.isFindBarVisible)
    }

    /// サイドバーの開閉などで幅が変わっても、読んでいた所を一番上に保つ。
    @Test func resizingKeepsTheReadingPosition() throws {
        let long = (0..<400).map {
            String(format: "[%02d:%02d] A: ", $0 / 60, $0 % 60) + String(repeating: "長い発言です。", count: 12)
        }.joined(separator: "\n")
        let document = MinutesPreview(transcript: long).document()
        let (window, scroll) = window(document, width: 900)
        defer { window.close() }
        let target = document.timestamps[200].range.location
        let line = try #require(scroll.textView.lineRect(at: target))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: line.minY))
        #expect(scroll.textView.firstVisibleCharacter == target)
        for width in [500.0, 760, 420, 900] {
            window.setContentSize(NSSize(width: width, height: 300))
            window.layoutIfNeeded()
            let first = scroll.textView.firstVisibleCharacter
            #expect(document.timestamp(onLineAt: first)?.seconds == 200)
        }
        // 別の文書は先頭から。同じ会議の読み直しは、その位置のまま。
        scroll.show(MinutesPreview(transcript: long).document(keepsPosition: true))
        #expect(document.timestamp(onLineAt: scroll.textView.firstVisibleCharacter)?.seconds == 200)
        scroll.show(MinutesPreview(transcript: long).document())
        #expect(scroll.textView.firstVisibleCharacter == 0)
    }

    /// 途中を読んでいるときは先にまとめて配置する。折り返しと高さは、初めからその幅で開いたときと同じ。
    /// 配置の幅が 1 回の変更で行き来すると、配置がそのたびに捨てられて遅くなる。
    @Test func resizingLaysOutLikeOpeningAtThatWidth() throws {
        let long = (0..<400).map {
            String(format: "[%02d:%02d] A: ", $0 / 60, $0 % 60) + String(repeating: "長い発言です。", count: 12)
        }.joined(separator: "\n")
        let document = MinutesPreview(transcript: long).document()
        let (window, scroll) = window(document, width: 900)
        defer { window.close() }
        let target = document.timestamps[200].range.location
        scroll.contentView.scroll(to: NSPoint(x: 0, y: try #require(scroll.textView.lineRect(at: target)).minY))
        let changes = WidthChanges()
        scroll.textView.layoutManager?.delegate = changes
        for width in [500.0, 760, 420, 900] {
            changes.count = 0
            window.setContentSize(NSSize(width: width, height: 300))
            window.layoutIfNeeded()
            #expect(changes.count == 1)
            let (freshWindow, fresh) = self.window(document, width: width)
            defer { freshWindow.close() }
            #expect(scroll.textView.frame.width == fresh.textView.frame.width)
            #expect(scroll.textView.textContainer?.size.width == fresh.textView.textContainer?.size.width)
            for index in [0, 200, 399] {
                let character = document.timestamps[index].range.location
                #expect(scroll.textView.lineRect(at: character) == fresh.textView.lineRect(at: character))
            }
            // 表示の枠の高さは画素に丸められるので、本文が使った高さで比べる。
            let heights = try [scroll.textView, fresh.textView].map { view in
                let container = try #require(view.textContainer)
                view.layoutManager?.ensureLayout(for: container)
                return view.layoutManager?.usedRect(for: container).height
            }
            #expect(heights[0] == heights[1])
        }
    }
}

/// 本文を配置する幅が変わった回数。
private final class WidthChanges: NSObject, NSLayoutManagerDelegate {
    var count = 0

    func layoutManager(
        _ layoutManager: NSLayoutManager, textContainer: NSTextContainer, didChangeGeometryFrom oldSize: NSSize
    ) {
        if textContainer.size.width != oldSize.width { count += 1 }
    }
}
