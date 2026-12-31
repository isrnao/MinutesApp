import AppKit
import MinutesCore
import SwiftUI

/// 議事録の本文。表を描くために TextKit 1 の `NSTextView` を使う。読み取り専用で、選択・コピー・検索ができる。
struct PreviewText: NSViewRepresentable {
    let document: PreviewDocument
    /// 文字起こしの時刻を押せるか（録音の位置との対応を確かめられたときだけ）。
    let canJump: Bool
    let jump: (Int) -> Void
    /// 増えたら、本文にキーボードの操作を移す。
    let focusRequest: Int

    func makeNSView(context: Context) -> PreviewScrollView { PreviewScrollView() }

    func updateNSView(_ scroll: PreviewScrollView, context: Context) {
        let view = scroll.textView
        view.jump = jump
        if view.document !== document { scroll.show(document) }
        view.setJumpEnabled(canJump)
        if view.focusRequest != focusRequest {
            view.focusRequest = focusRequest
            view.takeFocus()
        }
    }
}

final class PreviewScrollView: NSScrollView {
    let textView: PreviewTextView
    /// 一番上に置いた文字と、そのときの位置。続けて幅が変わっても、少しずつずれないようにする。
    private var held: (character: Int, position: CGFloat)?

    init() {
        let scroll = NSTextView.scrollableTextView()
        let size = scroll.contentSize
        textView = PreviewTextView(frame: NSRect(origin: .zero, size: size))
        super.init(frame: NSRect(origin: .zero, size: size))
        hasVerticalScroller = true
        drawsBackground = true
        // NSTextTable のセルを横に並べるため、本文を入れる前に TextKit 1 に切り替える。
        _ = textView.layoutManager
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.textContainerInset = NSSize(width: 26, height: 22)
        documentView = textView
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    func show(_ document: PreviewDocument) {
        let anchor = document.keepsPosition && textView.document != nil ? anchor : 0
        textView.show(document)
        scroll(to: anchor)
    }

    /// 幅が変わると行の折り返しが変わる。サイドバーの開閉でも、読んでいた所を一番上に保つ。
    override func setFrameSize(_ newSize: NSSize) {
        guard newSize != frame.size, textView.document != nil else {
            super.setFrameSize(newSize)
            return
        }
        // 先頭では、上の余白も含めてそのまま見せる。
        let anchor = contentView.bounds.minY > 0 ? anchor : 0
        super.setFrameSize(newSize)
        tile()
        scroll(to: anchor)
    }

    /// 前に置いてから動かしていなければ、同じ文字。
    private var anchor: Int {
        if let held, held.position == contentView.bounds.minY { return held.character }
        return textView.firstVisibleCharacter
    }

    private func scroll(to character: Int) {
        let line = character > 0 ? textView.lineRect(at: character) : nil
        let target = NSRect(origin: NSPoint(x: 0, y: line?.minY ?? 0), size: contentView.bounds.size)
        if line != nil { textView.ensureLayout(through: target) }
        contentView.scroll(to: contentView.constrainBoundsRect(target).origin)
        reflectScrolledClipView(contentView)
        held = (character, contentView.bounds.minY)
    }
}

final class PreviewTextView: NSTextView {
    private(set) var document: PreviewDocument?
    var jump: ((Int) -> Void)?
    var focusRequest = 0
    private var canJump = false
    private var waitsForWindow = false

    func show(_ document: PreviewDocument) {
        self.document = document
        canJump = false
        textStorage?.setAttributedString(document.text)
        setSelectedRange(NSRange(location: 0, length: 0))
    }

    /// 色は表示だけに付ける（コピーした文字には付かない）。
    func setJumpEnabled(_ enabled: Bool) {
        guard enabled != canJump, let document, let layoutManager else { return }
        canJump = enabled
        for timestamp in document.timestamps {
            if enabled {
                layoutManager.addTemporaryAttribute(
                    .foregroundColor, value: NSColor.linkColor, forCharacterRange: timestamp.range)
            } else {
                layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: timestamp.range)
            }
        }
    }

    func takeFocus() {
        if let window { window.makeFirstResponder(self) } else { waitsForWindow = true }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if waitsForWindow, let window {
            waitsForWindow = false
            window.makeFirstResponder(self)
        }
    }

    // MARK: - 位置

    /// 幅が変わったら、見えている所までを先にまとめて配置する。
    /// AppKit に任せると数行ずつ配置し直すので、長い本文の途中では 5〜10 倍の時間がかかり、画面が止まる。
    override func setFrameSize(_ newSize: NSSize) {
        if newSize.width != frame.width, let layoutManager, let textContainer,
            let shown = enclosingScrollView?.contentView.bounds, shown.minY > 0
        {
            let bottom = NSPoint(x: 0, y: shown.maxY - textContainerOrigin.y)
            let glyph = layoutManager.glyphIndex(for: bottom, in: textContainer)
            let last = layoutManager.characterIndexForGlyph(at: glyph)
            // 配置の途中で高さを合わせさせない。まだ古い幅に戻されて、配置がすべて捨てられる。
            isVerticallyResizable = false
            textContainer.size.width = max(0, newSize.width - textContainerInset.width * 2)
            layoutManager.ensureLayout(
                forCharacterRange: NSRange(location: 0, length: min(last + 1, textStorage?.length ?? 0)))
            isVerticallyResizable = true
        }
        super.setFrameSize(newSize)
    }

    /// 画面の一番上に見えている文字。
    var firstVisibleCharacter: Int {
        guard let layoutManager, let textContainer, layoutManager.numberOfGlyphs > 0 else { return 0 }
        // 位置は画素に丸められるので、わずかに見えているだけの行は数えない。
        let point = NSPoint(x: 0, y: max(0, visibleRect.minY + 1 - textContainerOrigin.y))
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        return layoutManager.characterIndexForGlyph(at: glyph)
    }

    func lineRect(at character: Int) -> NSRect? {
        guard let layoutManager, character < (textStorage?.length ?? 0) else { return nil }
        let glyph = layoutManager.glyphIndexForCharacter(at: character)
        return layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            .offsetBy(dx: 0, dy: textContainerOrigin.y)
    }

    /// 長い文は、見える所から順に配置される。移る先まで高さが足りないと、手前で止まってしまう。
    func ensureLayout(through rect: NSRect) {
        guard let layoutManager, let textContainer, frame.maxY < rect.maxY else { return }
        layoutManager.ensureLayout(
            forBoundingRect: rect.offsetBy(dx: 0, dy: -textContainerOrigin.y), in: textContainer)
        sizeToFit()
    }

    private func timestamp(under event: NSEvent) -> TranscriptTimestamp? {
        guard canJump, let document, let layoutManager, let textContainer, layoutManager.numberOfGlyphs > 0 else {
            return nil
        }
        var point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point) else { return nil }
        point.x -= textContainerOrigin.x
        point.y -= textContainerOrigin.y
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        // 行の右の余白でも最後の文字が返るので、文字の上にあるかを確かめる。
        guard
            layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
                .contains(point)
        else { return nil }
        return document.timestamp(at: layoutManager.characterIndexForGlyph(at: glyph))
    }

    // MARK: - 操作

    /// 押して離した所が同じ時刻なら移動する。ドラッグでの選択と、選択を広げる操作は、そのまま選択に使う。
    override func mouseDown(with event: NSEvent) {
        let pressed = timestamp(under: event)
        super.mouseDown(with: event)
        guard let pressed, event.clickCount == 1,
            event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control]), selectedRange().length == 0,
            let released = NSApp.currentEvent, released.type == .leftMouseUp, timestamp(under: released) == pressed
        else { return }
        jump?(pressed.seconds)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if timestamp(under: event) != nil { NSCursor.pointingHand.set() }
    }

    /// 選んだ行の時刻へ移動する（検索で見つけた発言から、キーボードだけで聞けるように）。
    @discardableResult
    private func jumpFromSelection() -> Bool {
        guard canJump, let found = document?.timestamp(onLineAt: selectedRange().location) else { return false }
        jump?(found.seconds)
        return true
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.shift, .command, .option, .control])
        if modifiers.isEmpty, event.charactersIgnoringModifiers == "\r", jumpFromSelection() { return }
        super.keyDown(with: event)
    }

    /// メニューバーだけのアプリなので、検索のメニューに頼らない。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.shift, .command, .option, .control])
        let action: NSTextFinder.Action? =
            switch (modifiers, event.charactersIgnoringModifiers?.lowercased()) {
            case ([.command], "f"): .showFindInterface
            case ([.command], "g"): .nextMatch
            case ([.command, .shift], "g"): .previousMatch
            default: nil
            }
        guard let action else { return super.performKeyEquivalent(with: event) }
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        performTextFinderAction(sender)
        return true
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let actions = super.accessibilityCustomActions() ?? []
        guard canJump, document?.timestamps.isEmpty == false else { return actions }
        return actions + [
            NSAccessibilityCustomAction(name: "選んだ行の時刻へ録音を移動") { [weak self] in
                self?.jumpFromSelection() ?? false
            }
        ]
    }
}
