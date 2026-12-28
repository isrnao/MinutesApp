import AppKit
import MinutesCore
import SwiftUI

/// 現在の状態だけを再生する。状態が変わったときは前の猫を一瞬表示しないよう先頭の絵から始める。
struct MenuAnimation: View {
    let icon: MenuBarIcon
    let label: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position: (icon: MenuBarIcon, index: Int)?

    var body: some View {
        let reel = MenuFrames.cached(icon)
        let index = !reduceMotion && position?.icon == icon ? position?.index ?? 0 : 0
        // MenuBarExtra は accessibilityLabel をステータス項目へ渡さないので、画像の説明に入れる。
        Image(nsImage: reel.image(at: index, description: label))
            .renderingMode(icon == .recording ? .original : .template)
            .task(id: reduceMotion ? nil : icon) {
                position = nil
                guard !reduceMotion, reel.frames.count > 1 else { return }
                var frame = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(reel.frames[frame].seconds), tolerance: .milliseconds(6))
                    guard !Task.isCancelled else { return }
                    frame = (frame + 1) % reel.frames.count
                    position = (icon, frame)
                }
            }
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

    func image(at index: Int, description: String) -> NSImage {
        let image = frames[index].image
        guard let copy = image.copy() as? NSImage else { return image }
        copy.accessibilityDescription = description
        return copy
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
