import AppKit
import MinutesCore
import Testing

@testable import Gijineko

/// メニューバーの猫。項目の絵を替えずに、見た目だけを進める。
@MainActor struct MenuAnimationTests {
    /// 組み立ては Tests へのリンク越しに行うので、先に実際の場所へ直す。
    private static let icons = URL(filePath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Support/Icons")

    private func reel(_ icon: MenuBarIcon) throws -> MenuFrames {
        try MenuFrames(icon: icon, bundle: #require(Bundle(path: Self.icons.path)))
    }

    /// 描き直しの回数を数えるボタン。
    private final class CountingButton: NSButton {
        var images = 0
        var redraws = 0
        override var image: NSImage? { didSet { images += 1 } }
        override var needsDisplay: Bool { didSet { if needsDisplay { redraws += 1 } } }
        var canvases: [MenuCanvas] { subviews.compactMap { $0 as? MenuCanvas } }
    }

    private func button(_ image: NSImage) -> (window: NSWindow, button: CountingButton) {
        let button = CountingButton(frame: NSRect(x: 0, y: 0, width: 36, height: 22))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = image
        let window = NSWindow(contentRect: button.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = button
        return (window, button)
    }

    private func pixels(_ view: NSView) throws -> [UInt8] {
        let size = view.bounds.size
        let width = Int(size.width) * 2
        let height = Int(size.height) * 2
        let picture = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
        picture.size = size
        view.cacheDisplay(in: view.bounds, to: picture)
        let data = try #require(picture.bitmapData)
        return Array(UnsafeBufferPointer(start: data, count: width * height * 4))
    }

    /// 重ねた猫は、項目の絵として渡した猫と、明暗のどちらでも同じ位置・同じ色になる。
    @Test(arguments: MenuBarIcon.allCases)
    func overlayMatchesTheButtonsOwnDrawing(icon: MenuBarIcon) throws {
        let reel = try reel(icon)
        #expect(reel.frames.count > 1)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let own = button(reel.still(description: ""))
            let covered = button(reel.blank(description: ""))
            let canvas = MenuCanvas(over: covered.button)
            for shown in [own.button, covered.button] { shown.appearance = NSAppearance(named: name) }
            #expect(try pixels(covered.button).allSatisfy { $0 == 0 }, "透明な絵だけでは何も見えない")
            for frame in [reel.frames[0], reel.frames[reel.frames.count / 2]] {
                own.button.image = frame.image
                canvas.show(frame.image)
                let expected = try pixels(own.button)
                let actual = try pixels(covered.button)
                #expect(expected.contains { $0 > 0 })
                let gap = zip(expected, actual).map { abs(Int($0) - Int($1)) }.max() ?? 0
                #expect(gap <= 3, "\(icon) \(name.rawValue)")
            }
        }
    }

    /// 見せたまま明暗が変わっても、次のコマを待たずに色が追う。
    @Test func appearanceChangeRepaintsTheCurrentFrame() throws {
        let reel = try reel(.idle)
        let covered = button(reel.blank(description: ""))
        MenuCanvas(over: covered.button).show(reel.frames[0].image)
        covered.button.appearance = NSAppearance(named: .aqua)
        let light = try pixels(covered.button)
        covered.button.appearance = NSAppearance(named: .darkAqua)
        #expect(try pixels(covered.button) != light)
    }

    /// コマを進めても、項目の絵の差し替えと描き直しは起きない（起きると、待機中でも 1 コアの 5% を超える）。
    @Test func framesAdvanceWithoutTouchingTheButton() async throws {
        let reel = try reel(.watching)
        let covered = button(reel.blank(description: ""))
        let stage = MenuStage()
        let playing = Task { await stage.play(reel, on: { covered.button }) }
        defer { playing.cancel() }
        try await waitUntil { stage.isPlaying }
        let canvas = try #require(covered.button.canvases.first)
        let picture = try #require(canvas.layer?.sublayers?.first)
        // 窓が初めて表示の準備をするときにも、1 度だけ描き直しが起きる。先に済ませて、コマの分だけを数える。
        covered.window.displayIfNeeded()
        let images = covered.button.images
        let redraws = covered.button.redraws
        var seen: [CGImage] = []
        try await waitUntil {
            // contents は CGImage だけを入れている。
            if let contents = picture.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
                let image = contents as! CGImage
                if seen.last !== image { seen.append(image) }
            }
            return seen.count >= 4
        }
        #expect(covered.button.images == images)
        #expect(covered.button.redraws == redraws)
    }

    /// 状態が変わったら、同じ覆いで先頭の絵から始め、写しも作り直させる。
    @Test func switchingTheIconStartsFromItsFirstFrame() async throws {
        let covered = button(try reel(.idle).blank(description: ""))
        let stage = MenuStage()
        let idle = Task { [reel = try reel(.idle)] in await stage.play(reel, on: { covered.button }) }
        try await waitUntil { stage.isPlaying }
        idle.cancel()
        await idle.value
        let redraws = covered.button.redraws

        let next = try reel(.recording)
        let recording = Task { await stage.play(next, on: { covered.button }) }
        defer { recording.cancel() }
        try await waitUntil { covered.button.redraws > redraws }
        #expect(covered.button.canvases.count == 1)
        let own = button(next.still(description: ""))
        for shown in [own.button, covered.button] { shown.appearance = NSAppearance(named: .darkAqua) }
        let gap = zip(try pixels(own.button), try pixels(covered.button)).map { abs(Int($0) - Int($1)) }.max() ?? 0
        #expect(gap <= 3)
    }

    /// 「視差効果を減らす」では覆いを外し、説明つきの静止画だけにする。
    @Test func stoppingLeavesTheStillImage() async throws {
        let reel = try reel(.idle)
        let covered = button(reel.blank(description: ""))
        let stage = MenuStage()
        let playing = Task { await stage.play(reel, on: { covered.button }) }
        try await waitUntil { stage.isPlaying }
        playing.cancel()
        await playing.value
        stage.stop()
        #expect(!stage.isPlaying)
        #expect(covered.button.canvases.isEmpty)
    }

    /// 項目が見つからない間は、静止画のまま待ち、見つかったら動かす。
    @Test func waitsForTheButton() async throws {
        let reel = try reel(.watching)
        let covered = button(reel.blank(description: ""))
        let stage = MenuStage()
        var ready = false
        var asked = 0
        let playing = Task {
            await stage.play(
                reel,
                on: {
                    asked += 1
                    return ready ? covered.button : nil
                })
        }
        defer { playing.cancel() }
        try await waitUntil { asked >= 2 }
        #expect(!stage.isPlaying)
        ready = true
        try await waitUntil { stage.isPlaying }
    }

    /// 読み上げの説明・幅・色の扱いは、動かすときも止めるときも同じ。クリックは下のボタンに届く。
    @Test(arguments: MenuBarIcon.allCases)
    func descriptionAndSizeStayTheSame(icon: MenuBarIcon) throws {
        let reel = try reel(icon)
        for image in [reel.still(description: "議事ねこ、待機中"), reel.blank(description: "議事ねこ、待機中")] {
            #expect(image.accessibilityDescription == "議事ねこ、待機中")
            #expect(image.size == NSSize(width: 20, height: 18))
            #expect(image.isTemplate == (icon != .recording))
        }
        let covered = button(reel.blank(description: ""))
        let canvas = MenuCanvas(over: covered.button)
        #expect(canvas.hitTest(NSPoint(x: 18, y: 11)) == nil)
        #expect(covered.button.hitTest(NSPoint(x: 18, y: 11)) === covered.button)
        #expect(!canvas.isAccessibilityElement())
    }
}
