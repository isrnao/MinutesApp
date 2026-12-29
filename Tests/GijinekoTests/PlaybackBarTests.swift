import AppKit
import MinutesCore
import MinutesPipeline
import SwiftUI
import Testing

@testable import Gijineko

/// 再生バーの配置。描いた画像で確かめる。
@MainActor struct PlaybackBarTests {
    /// 一覧つきの最初の大きさでは、詳細側が 750 pt になる。1 行に並ぶ下限の近くで、文字が省略されていた。
    @Test func recordingTotalIsNotTruncated() async throws {
        let rig = try LibraryModelTests.Rig()
        defer { rig.box.remove() }
        let name = try rig.box.add("定例", audio: Data(count: 3_700_000))
        try await rig.openList()
        try await rig.select(name)
        try await waitUntil { rig.model.playback.canPlay }

        let full = try linkWidth(in: PlaybackBar(library: rig.model), width: 1200)
        #expect(full > 80)
        for width in stride(from: 700.0, through: 800, by: 10) {
            let shown = try linkWidth(in: PlaybackBar(library: rig.model), width: width)
            #expect(abs(shown - full) <= 1, "幅 \(width)")
        }
    }

    /// 音源や速度を替えても、シークバーと本文の位置は動かない。長い名前を選ぶと、バーが下の行に移っていた。
    @Test func switchingSourceAndRateKeepsTheSliderInPlace() async throws {
        let rig = try LibraryModelTests.Rig()
        defer { rig.box.remove() }
        let name = try rig.box.add("定例", audio: Data(count: 3_700_000))
        try await rig.openList()
        try await rig.select(name)
        try await waitUntil { rig.model.playback.canPlay }

        // 狭い 3 行から 1 行までの、どの並べ方でも。
        for width in stride(from: 320.0, through: 900, by: 20) {
            let host = NSHostingView(rootView: PlaybackBar(library: rig.model).frame(width: width))
            func layout() throws -> [NSRect] {
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                host.layoutSubtreeIfNeeded()
                let slider = try #require(Self.slider(in: host))
                return [host.frame, slider.convert(slider.bounds, to: host)]
            }
            rig.model.selectTrack(.mix)
            try await waitUntil { rig.model.playback.canPlay }
            let first = try layout()
            for track in [RecordingTrack.app, .mic, .mix] {
                rig.model.selectTrack(track)
                #expect(!rig.model.playback.canControl)
                #expect(try layout() == first, "幅 \(width)、\(track) を確かめている間")
                try await waitUntil { rig.model.playback.canPlay }
                #expect(try layout() == first, "幅 \(width)、\(track)")
            }
            for rate in PlaybackModel.rates.reversed() {
                rig.model.playback.setRate(rate)
                #expect(try layout() == first, "幅 \(width)、速度 \(rate)")
            }
        }
    }

    private static func slider(in view: NSView) -> PositionSliderView? {
        if let slider = view as? PositionSliderView { return slider }
        return view.subviews.lazy.compactMap { slider(in: $0) }.first
    }

    /// リンクの色で描かれた範囲の幅（pt）。再生バーでは「録音合計」だけがこの色になる。
    private func linkWidth(in bar: PlaybackBar, width: CGFloat) throws -> Double {
        let host = NSHostingView(rootView: bar.frame(width: width))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        // 画素の並びを決めてから読む。
        let (columns, rows) = (image.pixelsWide, image.pixelsHigh)
        let context = try #require(
            CGContext(
                data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: columns * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(try #require(image.cgImage), in: CGRect(x: 0, y: 0, width: columns, height: rows))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let blue = (0..<columns).filter { x in
            (0..<rows).contains { y in
                let offset = (y * columns + x) * 4
                return Int(pixels[offset + 2]) > Int(pixels[offset]) + 100
            }
        }
        guard let first = blue.first, let last = blue.last else { return 0 }
        return Double(last - first + 1) * width / Double(columns)
    }
}
