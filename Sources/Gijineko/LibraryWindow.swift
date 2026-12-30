import AppKit
import MinutesCore
import MinutesPipeline
import SwiftUI

/// 「議事録と録音」のウインドウ。完成した議事録を開くときも、履歴を開くときも、同じ 1 つを使う。
/// 開いている間だけ持つ。メニューバーだけのアプリなので、前に出すのは AppKit で行う。
final class LibraryWindowController: NSObject, NSWindowDelegate {
    private static let minimumSize = NSSize(width: 360, height: 260)
    /// 本文だけのときと、一覧も出すとき。
    private static let documentSize = NSSize(width: 740, height: 640)
    private static let librarySize = NSSize(width: 1000, height: 680)
    /// これより狭ければ、一覧を畳んで本文に使う。
    private static let sidebarMinimumWidth: CGFloat = 600

    let model: LibraryModel
    private var window: LibraryWindow?
    private var loading: Task<Void, Never>?
    private var confirmation: NSAlert?
    /// 利用者が大きさを決めたあとは、こちらから変えない。
    private var isResizedByUser = false
    private var unmountObserver: (any NSObjectProtocol)?

    init(model: LibraryModel = LibraryModel()) {
        self.model = model
        super.init()
        model.confirm = { [weak self] in await self?.confirm($0) ?? false }
        model.dismissConfirmation = { [weak self] in self?.dismissConfirmation() }
        model.willShowSidebar = { [weak self] in self?.makeRoomForSidebar() }
    }

    /// 完成した議事録を開く。
    func open(_ url: URL) {
        loading?.cancel()
        // 投げたままにする Task: このウインドウが持ち、別の議事録を開くか閉じたら取り消す。
        loading = Task { [weak self] in
            let preview = await MinutesPreview.read(url)
            guard let self, !Task.isCancelled else { return }
            self.loading = nil
            guard let preview else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                return
            }
            self.model.open(preview, at: url)
            self.show(Self.documentSize)
        }
    }

    /// メニューから履歴を開く。
    func openList() {
        loading?.cancel()
        loading = nil
        let isNew = window == nil
        model.openList()
        show(Self.librarySize)
        if !isNew { makeRoomForSidebar() }
    }

    private func show(_ size: NSSize) {
        let window = window ?? makeWindow(size)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow(_ size: NSSize) -> LibraryWindow {
        let window = LibraryWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered,
            defer: false)
        window.model = model
        window.isReleasedWhenClosed = false
        window.delegate = self
        let content = NSHostingController(rootView: LibraryView(library: model))
        // 中身の都合で大きさを変えさせない。
        content.sizingOptions = []
        content.sceneBridgingOptions = [.title, .toolbars]
        window.contentViewController = content
        window.setContentSize(size)
        window.center()
        if let visible = window.screen?.visibleFrame {
            window.setFrame(Self.fit(window.frame, in: visible), display: false)
        }
        self.window = window
        isResizedByUser = false
        // 保存先のディスクが外れても、再生は先読みした分だけ続く。すぐに読み直して止める。
        unmountObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.refreshSoon() }
        }
        return window
    }

    private static func fit(_ frame: NSRect, in visible: NSRect) -> NSRect {
        var frame = frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        return frame
    }

    private func makeRoomForSidebar() {
        guard let window, let visible = window.screen?.visibleFrame, !window.styleMask.contains(.fullScreen) else {
            return
        }
        // 利用者が決めた大きさは、一覧が入らないときだけ広げる。
        let width = isResizedByUser ? Self.sidebarMinimumWidth : Self.librarySize.width
        guard window.frame.width < width else { return }
        var frame = window.frame
        frame.size.width = width
        window.setFrame(Self.fit(frame, in: visible), display: true)
    }

    // MARK: - 確認

    private func confirm(_ plan: TrashPlan) async -> Bool {
        guard let window, window.attachedSheet == nil else { return false }
        let alert = Self.alert(for: plan)
        confirmation = alert
        let response = await alert.beginSheetModal(for: window)
        confirmation = nil
        return response == .alertFirstButtonReturn
    }

    static func alert(for plan: TrashPlan) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = plan.question
        alert.informativeText = plan.details
        let contents = NSHostingView(rootView: TrashContents(items: plan.items))
        contents.frame.size = contents.fittingSize
        alert.accessoryView = contents
        let action = alert.addButton(withTitle: "ゴミ箱に移す")
        action.hasDestructiveAction = true
        // Return では移さない。
        action.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: "キャンセル")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = cancel
        return alert
    }

    private func dismissConfirmation() {
        guard let window, let sheet = confirmation?.window, sheet.sheetParent == window else { return }
        window.endSheet(sheet, returnCode: .cancel)
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) { model.refreshSoon() }

    /// `NSHostingController` が中身に合わせて `minSize` を書き換えるので、ここで止める。
    func windowWillResize(_ sender: NSWindow, to size: NSSize) -> NSSize {
        NSSize(width: max(size.width, Self.minimumSize.width), height: max(size.height, Self.minimumSize.height))
    }

    func windowDidEndLiveResize(_ notification: Notification) { isResizedByUser = true }

    func windowDidResize(_ notification: Notification) {
        guard let window, model.showsSidebar, window.inLiveResize, window.frame.width < Self.sidebarMinimumWidth
        else { return }
        model.showsSidebar = false
    }

    func windowWillClose(_ notification: Notification) {
        loading?.cancel()
        loading = nil
        model.close()
        if let unmountObserver { NSWorkspace.shared.notificationCenter.removeObserver(unmountObserver) }
        unmountObserver = nil
        window?.contentViewController = nil
        window = nil
    }
}

/// キーボードの操作。メニューバーだけのアプリなので、メニューの項目に頼らない。
final class LibraryWindow: NSWindow {
    weak var model: LibraryModel?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let model, event.type == .keyDown, attachedSheet == nil {
            switch (Self.modifiers(event), event.charactersIgnoringModifiers?.lowercased()) {
            case ([.command], "r"):
                Task { await model.refresh() }
                return true
            case ([.command, .control], "s"):
                model.showsSidebar.toggle()
                return true
            case ([.command], "w"):
                performClose(nil)
                return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, controlPlayback(event) { return }
        super.sendEvent(event)
    }

    /// 文字の入力と、本文を選んでいるときの操作は、そちらを優先する。
    private func controlPlayback(_ event: NSEvent) -> Bool {
        guard let model, !model.isTrashing, attachedSheet == nil, Self.modifiers(event) == [.option],
            model.playback.canControl
        else { return false }
        if let text = firstResponder as? NSTextView,
            text.isEditable || text.hasMarkedText() || text.selectedRange().length > 0
        {
            return false
        }
        switch event.keyCode {
        case 49: if !event.isARepeat { model.playback.togglePlay() }
        case 123: model.playback.skip(-Tuning.playbackSkip)
        case 124: model.playback.skip(Tuning.playbackSkip)
        default: return false
        }
        return true
    }

    private static func modifiers(_ event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection([.shift, .command, .option, .control])
    }
}
