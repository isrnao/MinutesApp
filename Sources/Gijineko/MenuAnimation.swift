import AppKit
import MinutesCore
import SwiftUI

/// 現在の状態だけを再生する。状態が変わったときは前の猫を一瞬表示しないよう先頭の絵から始める。
struct MenuAnimation: View {
    let icon: MenuBarIcon
    let label: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var stage = MenuStage()

    var body: some View {
        let reel = MenuFrames.cached(icon)
        // MenuBarExtra は accessibilityLabel をステータス項目へ渡さないので、画像の説明に入れる。
        // 動かす間は説明と幅だけを持つ透明な絵を渡し、猫は MenuStage が上に重ねる。
        Image(nsImage: stage.isPlaying ? reel.blank(description: label) : reel.still(description: label))
            .renderingMode(icon == .recording ? .original : .template)
            .task(id: reduceMotion ? nil : icon) {
                guard !reduceMotion, reel.frames.count > 1 else { return stage.stop() }
                await stage.play(reel)
            }
    }
}

/// メニューバーの項目に透明な覆いを重ね、項目の絵を替えずに猫のコマを進める。
///
/// 項目の絵を 1 枚替えると、macOS 27 は Space と画面ごとの写しをすべて描き直し、そのたびに `MenuBarExtra` も
/// ラベルを作り直す。コマごとに替えると、待機中でも 1 コアの 5〜16% を使った（2026-12-30）。
/// 覆いのレイヤーの中身だけを替えれば、どちらも起きない。代わりに、使っていない Space の写しでは猫が止まる。
@Observable final class MenuStage {
    /// 覆いが項目に載っている。載せられなければ false のままで、SwiftUI の静止画が見える。
    private(set) var isPlaying = false
    @ObservationIgnored private var canvas: MenuCanvas?

    /// 取り消されるまで、くり返し再生する。
    func play(_ reel: MenuFrames, on findButton: @MainActor () -> NSButton? = MenuStage.statusButton) async {
        var index = 0
        var copiesAreStale = true
        while !Task.isCancelled {
            if canvas?.window == nil {
                canvas?.removeFromSuperview()
                canvas = findButton().map(MenuCanvas.init(over:))
                copiesAreStale = true
            }
            canvas?.show(reel.frames[index].image)
            if copiesAreStale, let button = canvas?.superview {
                // 写しは項目を描き直すときだけ作り直される。前の状態の猫を残さない。
                button.needsDisplay = true
                copiesAreStale = false
            }
            if isPlaying != (canvas != nil) { isPlaying = canvas != nil }
            try? await Task.sleep(for: .seconds(reel.frames[index].seconds), tolerance: .milliseconds(6))
            index = (index + 1) % reel.frames.count
        }
    }

    /// 覆いを外し、SwiftUI の静止画に戻す。
    func stop() {
        canvas?.removeFromSuperview()
        canvas = nil
        isPlaying = false
    }

    /// `MenuBarExtra` は項目を渡さないので、自分のウインドウから探す。項目は 1 つだけ。
    static func statusButton() -> NSButton? {
        func search(_ view: NSView) -> NSButton? {
            if let button = view as? NSStatusBarButton { return button }
            for child in view.subviews {
                if let button = search(child) { return button }
            }
            return nil
        }
        for window in NSApplication.shared.windows {
            if let button = window.contentView.flatMap(search) { return button }
        }
        return nil
    }
}

/// ボタンの絵と同じ位置・同じ色で猫を描く覆い。`draw(_:)` を使うと写しの描き直しを招くので、レイヤーだけを替える。
final class MenuCanvas: NSView {
    private let picture = CALayer()
    private var image: NSImage?
    /// 今の明暗で描いたコマ。くり返しのたびに描き直さない。
    private var drawn: [ObjectIdentifier: CGImage] = [:]

    init(over button: NSButton) {
        super.init(frame: button.bounds)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layer?.addSublayer(picture)
        button.addSubview(self)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// クリックは下のボタンに届ける。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        render()
    }

    /// メニューバーの明暗が変わったときと、macOS が写しごとに明暗を切り替えて描くときに呼ばれる。
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        drawn = [:]
        render()
    }

    /// コマは `MenuFrames` が持ち続けるので、同じ絵かどうかは参照で見分ける。
    func show(_ image: NSImage) {
        self.image = image
        render()
    }

    private func render() {
        guard let image, let button = superview as? NSButton, let cell = button.cell as? NSButtonCell,
            let contents = drawn[ObjectIdentifier(image)] ?? Self.draw(image, with: cell, in: button)
        else { return }
        drawn[ObjectIdentifier(image)] = contents
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.frame = convert(cell.imageRect(forBounds: button.bounds), from: button)
        picture.contents = contents
        CATransaction.commit()
    }

    /// 色は決め打ちにせず、ボタンのセルに描かせる。明暗やコントラストの設定が、ほかの項目とそろう。
    private static func draw(_ image: NSImage, with cell: NSButtonCell, in button: NSButton) -> CGImage? {
        let scale = 2.0
        let size = image.size
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        if button.isFlipped {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: button.isFlipped)
        button.effectiveAppearance.performAsCurrentDrawingAppearance {
            cell.drawImage(image, withFrame: NSRect(origin: .zero, size: size), in: button)
        }
        return context.makeImage()
    }
}

/// 事前に描いた 2x のコマを初回だけ展開する。同じ絵が続く区間は 1 回の待機で済む。
struct MenuFrames {
    struct Frame {
        let image: NSImage
        let seconds: Double
    }

    private static var cache: [MenuBarIcon: MenuFrames] = [:]
    private static let size = NSSize(width: 20, height: 18)
    let frames: [Frame]

    static func cached(_ icon: MenuBarIcon) -> MenuFrames {
        if let found = cache[icon] { return found }
        let reel = MenuFrames(icon: icon)
        cache[icon] = reel
        return reel
    }

    init(icon: MenuBarIcon, bundle: Bundle = .main) {
        if let frames = Self.load(icon, bundle: bundle) {
            self.frames = frames
        } else {
            // バンドルのない開発時も状態は伝える。
            let image =
                bundle.image(forResource: NSImage.Name(icon.rawValue))
                ?? NSImage(systemSymbolName: icon.fallbackSymbol, accessibilityDescription: nil)
                ?? NSImage()
            frames = [Frame(image: image, seconds: 0)]
        }
    }

    /// 動かさないときの絵。
    func still(description: String) -> NSImage {
        let image = frames[0].image
        guard let copy = image.copy() as? NSImage else { return image }
        copy.accessibilityDescription = description
        return copy
    }

    /// 猫を重ねる間の、項目の幅と説明だけを持つ透明な絵。
    func blank(description: String) -> NSImage {
        let image = NSImage(size: frames[0].image.size, flipped: false) { _ in true }
        image.isTemplate = frames[0].image.isTemplate
        image.accessibilityDescription = description
        return image
    }

    private static func load(_ icon: MenuBarIcon, bundle: Bundle) -> [Frame]? {
        let name = icon.rawValue.replacingOccurrences(of: "Template", with: "Frames")
        let color = icon == .recording
        guard let timingURL = bundle.url(forResource: "MenuFrames", withExtension: "json"),
            let data = try? Data(contentsOf: timingURL),
            let timings = try? JSONDecoder().decode([String: [Double]].self, from: data),
            let seconds = timings[icon.rawValue], !seconds.isEmpty, seconds.allSatisfy({ (0.02...10).contains($0) }),
            let url = bundle.url(forResource: name, withExtension: "png"),
            let png = try? Data(contentsOf: url), let sheet = NSBitmapImageRep(data: png)?.cgImage,
            sheet.width == (color ? 80 : 40), sheet.height == 36 * seconds.count
        else { return nil }

        var result: [Frame] = []
        for (index, duration) in seconds.enumerated() {
            let rect = CGRect(x: 0, y: index * 36, width: 40, height: 36)
            guard let light = sheet.cropping(to: rect) else { return nil }
            let image: NSImage
            if color {
                // 録音中は両目の赤を保ち、猫の体だけを描画先のメニューバーの明暗に合わせる。
                guard let dark = sheet.cropping(to: rect.offsetBy(dx: 40, dy: 0)) else { return nil }
                image = NSImage(size: size, flipped: false) { bounds in
                    let night = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                    guard let context = NSGraphicsContext.current?.cgContext else { return false }
                    context.draw(night ? dark : light, in: bounds)
                    return true
                }
                image.cacheMode = .never
            } else {
                image = NSImage(cgImage: light, size: size)
            }
            image.isTemplate = !color
            result.append(Frame(image: image, seconds: duration))
        }
        return result
    }
}

extension MenuBarIcon {
    fileprivate var fallbackSymbol: String {
        switch self {
        case .recording: "record.circle"
        case .permissionMissing: "exclamationmark.triangle"
        case .awaitingNames: "person.fill.checkmark"
        case .writing: "pencil"
        case .diarizing: "person.2"
        case .processing: "doc.text"
        case .watching: "eye"
        case .idle: "moon.zzz"
        }
    }
}
