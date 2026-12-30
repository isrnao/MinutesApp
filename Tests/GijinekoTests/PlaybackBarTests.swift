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

    /// 知らせの場所は下の余白を兼ねる。知らせが出ても高さは変わらず、出ていない間の空きは 1 行分に収まる。
    @Test func captionFitsInTheBottomMargin() async throws {
        let rig = try LibraryModelTests.Rig()
        defer { rig.box.remove() }
        let name = try rig.box.add("定例", audio: Data(count: 3_700_000))
        try await rig.openList()
        try await rig.select(name)
        try await waitUntil { rig.model.playback.canPlay }

        func height(_ width: CGFloat) -> CGFloat {
            NSHostingView(rootView: PlaybackBar(library: rig.model).frame(width: width)).fittingSize.height
        }
        let widths = Array(stride(from: CGFloat(320), through: 900, by: 20))
        let quiet = widths.map { height($0) }
        rig.model.playback.setRecording(true)
        let noticed = widths.map { height($0) }
        #expect(noticed == quiet)
        // 1 行に並ぶ幅。再生ボタンの行（約 35 pt）に、上の余白と知らせの 1 行だけを足した高さ。
        #expect(height(900) <= 60)
    }

    /// 再生できない音源や、まだ選んでいないときも、バーの高さと右の操作の位置は変わらない。
    @Test func failureAndChoiceKeepTheLayout() async throws {
        let rig = try LibraryModelTests.Rig(unplayable: [.appAudio: .empty, .micAudio: .notDownloaded])
        defer { rig.box.remove() }
        // 「録音合計」の文字の幅がそろうよう、どちらも合計を 6 MB にする。
        let name = try rig.box.add("定例", audio: Data(count: 2_000_000))
        // ミックスが無い会議は、音源を選ぶところから始まる。
        let unchosen = try rig.box.add(
            "別の会", minute: 5, kinds: [.minutes, .appAudio, .micAudio], audio: Data(count: 3_000_000))
        try await rig.openList()
        func fail(_ track: RecordingTrack) async throws {
            rig.model.selectTrack(track)
            try await waitUntil { rig.model.playback.phase == .failed(track == .app ? .empty : .notDownloaded) }
        }
        try await rig.select(name)
        try await waitUntil { rig.model.playback.canPlay }
        let playable = try layouts(of: rig.model)
        for track in [RecordingTrack.app, .mic] {
            try await fail(track)
            #expect(try layouts(of: rig.model) == playable, "\(track)")
        }
        try await rig.select(unchosen)
        #expect(rig.model.playback.track == nil)
        #expect(try layouts(of: rig.model) == playable)
        try await fail(.app)
        #expect(try layouts(of: rig.model) == playable)
    }

    private struct Layouts: Equatable {
        /// 狭い 3 行から 1 行までの、どの並べ方でも。
        let heights: [CGFloat]
        /// 右端の、速度と録音合計の画素。操作が右に並ぶ 2 行と 1 行で比べる。
        let options: [Data]
    }

    private func layouts(of model: LibraryModel) throws -> Layouts {
        let bar = PlaybackBar(library: model)
        let heights = stride(from: CGFloat(320), through: 900, by: 40).map { width in
            NSHostingView(rootView: bar.frame(width: width)).fittingSize.height
        }
        let options = try [560.0, 700, 760, 900].map { width in
            let image = try draw(bar, width: width)
            let scale = Double(image.columns) / width
            let (left, bottom) = (image.columns - Int(180 * scale), Int(46 * scale))
            return (0..<bottom).reduce(into: Data()) { part, y in
                part += image.pixels[((y * image.columns + left) * 4)..<((y + 1) * image.columns * 4)]
            }
        }
        return Layouts(heights: heights, options: options)
    }

    private static func slider(in view: NSView) -> PositionSliderView? {
        if let slider = view as? PositionSliderView { return slider }
        return view.subviews.lazy.compactMap { slider(in: $0) }.first
    }

    /// リンクの色で描かれた範囲の幅（pt）。再生バーでは「録音合計」だけがこの色になる。
    private func linkWidth(in bar: PlaybackBar, width: CGFloat) throws -> Double {
        let image = try draw(bar, width: width)
        let blue = (0..<image.columns).filter { x in
            (0..<image.rows).contains { y in
                let offset = (y * image.columns + x) * 4
                return Int(image.pixels[offset + 2]) > Int(image.pixels[offset]) + 100
            }
        }
        guard let first = blue.first, let last = blue.last else { return 0 }
        return Double(last - first + 1) * width / Double(image.columns)
    }

    private func draw(_ bar: PlaybackBar, width: CGFloat) throws -> (pixels: Data, columns: Int, rows: Int) {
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
        return (Data(bytes: try #require(context.data), count: columns * rows * 4), columns, rows)
    }
}
