import AppKit
import MinutesCore
import MinutesPipeline
import SwiftUI

/// 本文の上に固定する、録音の再生の操作。位置の更新では、ここだけを描き直す。
struct PlaybackBar: View {
    let library: LibraryModel
    @State private var showsSizes = false
    private var playback: PlaybackModel { library.playback }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .failed(let problem) = playback.phase {
                failure(problem)
            } else if playback.track == nil {
                choice
            } else {
                // 狭ければ、操作とスライダーを別の行に分ける。
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        transport
                        // 幅は右の操作を優先し、残りをスライダーに使う。同じ優先度だと、録音合計の文字が省略される。
                        timeline(minWidth: 180).layoutPriority(-1)
                        options
                    }
                    VStack(spacing: 6) {
                        HStack(spacing: 14) {
                            transport
                            Spacer(minLength: 8)
                            options
                        }
                        timeline(minWidth: 120)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        transport.frame(maxWidth: .infinity)
                        timeline(minWidth: 60)
                        FlowLayout(spacing: 10) { optionViews }
                    }
                }
            }
            if !captions.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(captions, id: \.self) { Text($0) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(library.isTrashing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("録音の再生")
    }

    private var captions: [String] {
        var lines: [String] = []
        if playback.isRecording { lines.append("録音中は再生できません。録音が終わると再生できます。") }
        if playback.phase == .preparing, playback.duration == nil { lines.append("準備中…") }
        if let notice = playback.notice { lines.append(notice) }
        // 今の設定から、過去の録音の中身は決められない。
        if playback.track == .mix { lines.append("マイク音声を含む場合があります") }
        if playback.duration != nil, !playback.canJump {
            lines.append("録音との時刻の対応を確認できないため、文字起こしの時刻からは移動できません")
        }
        return lines
    }

    // MARK: 操作

    private var transport: some View {
        HStack(spacing: 14) {
            Button {
                playback.skip(-Tuning.playbackSkip)
            } label: {
                Image(systemName: "gobackward.10").imageScale(.large)
            }
            .help("10秒戻す（⌥←）")
            .accessibilityLabel("10秒戻す")
            .disabled(!playback.canControl)
            Button {
                playback.togglePlay()
            } label: {
                Image(systemName: playback.wantsPlay ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.hierarchical)
            }
            .help(playback.wantsPlay ? "一時停止（⌥Space）" : "再生（⌥Space）")
            .accessibilityLabel(playback.wantsPlay ? "一時停止" : "再生")
            .disabled(!playback.canPlay)
            Button {
                playback.skip(Tuning.playbackSkip)
            } label: {
                Image(systemName: "goforward.10").imageScale(.large)
            }
            .help("10秒進む（⌥→）")
            .accessibilityLabel("10秒進む")
            .disabled(!playback.canControl)
        }
        .buttonStyle(.borderless)
    }

    private func timeline(minWidth: CGFloat) -> some View {
        let long = (playback.duration ?? 0) >= 3600
        return HStack(spacing: 8) {
            Text(playback.canControl ? LibraryText.clock(playback.displayedPosition, long: long) : "--:--")
                .accessibilityHidden(true)
            PositionSlider(playback: playback, position: playback.displayedPosition, duration: playback.duration)
                .frame(minWidth: minWidth, idealWidth: minWidth, maxWidth: .infinity)
            Text(playback.duration.map { LibraryText.clock($0, long: long) } ?? "--:--")
                .accessibilityLabel("総時間")
                .accessibilityValue(playback.duration.map(LibraryText.spoken) ?? "確認中")
        }
        .font(.callout.monospacedDigit())
        .fixedSize(horizontal: false, vertical: true)
    }

    private var options: some View { HStack(spacing: 10) { optionViews } }

    @ViewBuilder private var optionViews: some View {
        sourceMenu
        Menu {
            ForEach(PlaybackModel.rates, id: \.self) { rate in
                Toggle(
                    Self.rateLabel(rate),
                    isOn: Binding(get: { playback.rate == rate }, set: { _ in playback.setRate(rate) }))
            }
        } label: {
            Text(Self.rateLabel(playback.rate)).monospacedDigit()
        }
        .fixedSize()
        .help("再生速度")
        .accessibilityLabel("再生速度")
        .accessibilityValue(Self.rateLabel(playback.rate))
        sizes
    }

    private static func rateLabel(_ rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "ja_JP"))) + "×"
    }

    private var sourceMenu: some View {
        Menu {
            ForEach(RecordingTrack.allCases.filter { playback.files[$0] != nil }, id: \.self) { track in
                Toggle(
                    track.label + (playback.problem(of: track).map { "（\($0.message)）" } ?? ""),
                    isOn: Binding(get: { playback.track == track }, set: { _ in library.selectTrack(track) }))
            }
        } label: {
            Text(playback.track.map { "音源：\($0.label)" } ?? "音源を選択")
        }
        .fixedSize()
        .help("聞き取りにくいときは、音源を切り替えて同じ箇所を聞き直せます")
        .accessibilityLabel("音源")
        .accessibilityValue(playback.track?.label ?? "選んでいません")
    }

    /// 選んだ音源だけでなく、会議の録音の全部の大きさ。
    @ViewBuilder private var sizes: some View {
        if let meeting = library.meeting {
            Button("録音合計 \(LibraryText.total(meeting.recordingTotal))") { showsSizes.toggle() }
                .buttonStyle(.link)
                .lineLimit(1)
                // 折り返した行では上端でそろうので、隣のメニューと高さを合わせる。
                .frame(minHeight: 24)
                .help("録音ファイルの内訳")
                .popover(isPresented: $showsSizes, arrowEdge: .bottom) {
                    RecordingSizes(meeting: meeting).padding(16)
                }
        }
    }

    // MARK: 再生できないとき

    private var choice: some View {
        FlowLayout(spacing: 10) {
            sourceMenu
            sizes
        }
    }

    private func failure(_ problem: AudioProblem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("この音源を再生できません：\(problem.message)", systemImage: "exclamationmark.triangle")
                .fixedSize(horizontal: false, vertical: true)
            FlowLayout(spacing: 10) {
                Button("再試行") { if let track = playback.track { library.selectTrack(track) } }
                sourceMenu
                Button("Finderに表示") { library.revealInFinder(playback.track.map { [MeetingFileKind($0)] } ?? []) }
                sizes
            }
        }
    }
}

/// 録音の種類ごとの大きさ。
struct RecordingSizes: View {
    let meeting: SavedMeeting

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
            ForEach(meeting.recordings, id: \.kind) { file in
                GridRow {
                    Text(file.kind.label)
                    Text(file.size.map(LibraryText.bytes) ?? "不明").monospacedDigit().gridColumnAlignment(.trailing)
                }
                .accessibilityElement(children: .combine)
            }
            Divider()
            GridRow {
                Text("録音合計")
                Text(LibraryText.total(meeting.recordingTotal)).monospacedDigit()
            }
            .fontWeight(.semibold)
            .accessibilityElement(children: .combine)
        }
        .fixedSize()
    }
}

/// 標準のスライダー。押している間は一時停止し、離したときに 1 回だけ移る。
private struct PositionSlider: NSViewRepresentable {
    let playback: PlaybackModel
    let position: Double
    let duration: Double?

    func makeNSView(context: Context) -> PositionSliderView { PositionSliderView(playback: playback) }

    func updateNSView(_ slider: PositionSliderView, context: Context) {
        slider.isEnabled = duration != nil && context.environment.isEnabled
        let maximum = max(duration ?? 1, 0.001)
        if slider.maxValue != maximum { slider.maxValue = maximum }
        if !slider.isDragging, slider.doubleValue != position { slider.doubleValue = position }
    }
}

final class PositionSliderView: NSSlider {
    private weak var playback: PlaybackModel?
    private(set) var isDragging = false

    init(playback: PlaybackModel) {
        self.playback = playback
        super.init(frame: .zero)
        minValue = 0
        isContinuous = true
        target = self
        action = #selector(valueChanged)
        setAccessibilityLabel("再生位置")
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    @objc private func valueChanged() {
        guard let playback else { return }
        playback.seek(to: doubleValue)
    }

    /// 離すまでここから戻らない。標準の追跡は、macOS によっては押した直後に戻り、離した時が分からない（27 で確認）。
    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let playback, let window, let knob = (cell as? NSSliderCell)?.knobRect(flipped: isFlipped)
        else { return }
        // つまみの端を持っても、つまみは動かさない。
        let pressed = convert(event.locationInWindow, from: nil)
        let grip = knob.contains(pressed) ? pressed.x - knob.midX : 0
        isDragging = true
        playback.beginScrub()
        defer {
            isDragging = false
            playback.endScrub()
        }
        if grip == 0 { move(toKnobCenter: pressed.x, knobWidth: knob.width) }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), next.type == .leftMouseDragged {
            move(toKnobCenter: convert(next.locationInWindow, from: nil).x - grip, knobWidth: knob.width)
        }
    }

    private func move(toKnobCenter x: CGFloat, knobWidth: CGFloat) {
        doubleValue = Self.value(atKnobCenter: x, knobWidth: knobWidth, width: bounds.width, maximum: maxValue)
        playback?.scrub(to: doubleValue)
    }

    /// つまみの中心は、両端からつまみの半分だけ内側を動く。
    static func value(atKnobCenter x: CGFloat, knobWidth: CGFloat, width: CGFloat, maximum: Double) -> Double {
        let travel = width - knobWidth
        guard travel > 0 else { return 0 }
        return min(max((x - knobWidth / 2) / travel, 0), 1) * maximum
    }

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control])
        switch (plain, event.specialKey) {
        case (true, .leftArrow): playback?.skip(-Tuning.playbackKeyStep)
        case (true, .rightArrow): playback?.skip(Tuning.playbackKeyStep)
        default: super.keyDown(with: event)
        }
    }

    // MARK: 読み上げ

    override func accessibilityValue() -> Any? {
        guard isEnabled else { return "準備中" }
        return "\(LibraryText.spoken(maxValue))のうち\(LibraryText.spoken(doubleValue))"
    }

    override func accessibilityPerformIncrement() -> Bool {
        playback?.skip(Tuning.playbackSkip)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        playback?.skip(-Tuning.playbackSkip)
        return true
    }
}
