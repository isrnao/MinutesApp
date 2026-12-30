import AppKit
import MinutesCore
import MinutesPipeline
import SwiftUI

/// 本文の上に固定する、録音の再生の操作。位置の更新では、ここだけを描き直す。
struct PlaybackBar: View {
    let library: LibraryModel
    @State private var showsSizes = false
    /// 音源を切り替えて長さを確かめている間も、時刻の幅を変えない。
    @State private var wasLong = false
    private var playback: PlaybackModel { library.playback }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 狭ければ、操作とスライダーを別の行に分ける。再生できないときも、同じ並びのままにする。
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    transport
                    // 幅は右の操作を優先し、残りをスライダーに使う。同じ優先度だと、録音合計の文字が省略される。
                    timeline(minWidth: 120, isBesideTransport: true).layoutPriority(-1)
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
            // 知らせが出入りしても本文が上下しないよう、1 行分の場所をいつも空けておく。知らせが無い間は、ここが下の余白になる。
            Text(captions.isEmpty ? " " : captions)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(captions.isEmpty)
        }
        .onChange(of: playback.duration, initial: true) { _, new in
            if let new { wasLong = Self.isLong(new) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(library.isTrashing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("録音の再生")
    }

    /// 途中で出入りする知らせは 1 行にまとめ、行の数を変えない。操作への返事を先に出し、消えたら続く状態を出す。
    private var captions: String {
        let passing = [playback.isRecording ? "録音中は再生できません" : nil, playback.notice].compactMap(\.self)
            .joined(separator: "　")
        guard passing.isEmpty, playback.duration != nil, !playback.canJump else { return passing }
        return "録音と時刻が対応しないため、文字起こしの時刻からは移動できません"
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

    /// 再生できない音源では、同じ場所に理由と次の操作を出す。
    @ViewBuilder private func timeline(minWidth: CGFloat, isBesideTransport: Bool = false) -> some View {
        if case .failed(let problem) = playback.phase {
            ZStack(alignment: .leading) {
                slider(minWidth: minWidth).hidden()
                // 文字の長さで、行の分け方が変わらないようにする。
                failure(problem, isBesideTransport: isBesideTransport)
                    .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        } else {
            // 音源を選ぶまでは、読み上げる位置も長さも無い。
            slider(minWidth: minWidth).accessibilityHidden(playback.track == nil)
        }
    }

    private func slider(minWidth: CGFloat) -> some View {
        let long = playback.duration.map(Self.isLong) ?? wasLong
        return HStack(spacing: 8) {
            clock(playback.canControl ? playback.displayedPosition : nil, long: long, alignment: .trailing)
                .accessibilityHidden(true)
            PositionSlider(playback: playback, position: playback.displayedPosition, duration: playback.duration)
                .frame(minWidth: minWidth, idealWidth: minWidth, maxWidth: .infinity)
            clock(playback.duration, long: long, alignment: .leading)
                .accessibilityLabel("総時間")
                .accessibilityValue(playback.duration.map(LibraryText.spoken) ?? "確認中")
        }
        .font(.callout.monospacedDigit())
        .fixedSize(horizontal: false, vertical: true)
    }

    private static func isLong(_ seconds: Double) -> Bool { seconds >= 3600 }

    /// 長さを確かめている間も、同じ幅を取る。
    private func clock(_ seconds: Double?, long: Bool, alignment: Alignment) -> some View {
        Text(LibraryText.clock(0, long: long)).hidden()
            .overlay(alignment: alignment) {
                Text(seconds.map { LibraryText.clock($0, long: long) } ?? "--:--").fixedSize()
            }
    }

    private var options: some View { HStack(spacing: 10) { optionViews } }

    @ViewBuilder private var optionViews: some View {
        sourceMenu
        SteadyMenu(title: Self.rateLabel(playback.rate), titles: PlaybackModel.rates.map(Self.rateLabel)) {
            ForEach(PlaybackModel.rates, id: \.self) { rate in
                Toggle(
                    Self.rateLabel(rate),
                    isOn: Binding(get: { playback.rate == rate }, set: { _ in playback.setRate(rate) }))
            }
        }
        .help("再生速度")
        .accessibilityLabel("再生速度")
        .accessibilityValue(Self.rateLabel(playback.rate))
        sizes
    }

    private static func rateLabel(_ rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "ja_JP"))) + "×"
    }

    private var sourceMenu: some View {
        SteadyMenu(
            title: playback.track.map(Self.sourceTitle) ?? "音源を選択",
            titles: RecordingTrack.allCases.map(Self.sourceTitle)
        ) {
            ForEach(RecordingTrack.allCases.filter { playback.files[$0] != nil }, id: \.self) { track in
                Toggle(
                    track.label + (playback.problem(of: track).map { "（\($0.message)）" } ?? ""),
                    isOn: Binding(get: { playback.track == track }, set: { _ in library.selectTrack(track) }))
            }
        }
        .help("音源")
        .accessibilityLabel("音源")
        .accessibilityValue(playback.track?.label ?? "未選択")
    }

    private static func sourceTitle(_ track: RecordingTrack) -> String { "音源：\(track.label)" }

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

    /// 再生ボタンの隣で幅が足りなければ、ボタンの高さに収まる 2 行にする。
    @ViewBuilder private func failure(_ problem: AudioProblem, isBesideTransport: Bool) -> some View {
        let line = HStack(spacing: 12) {
            reason(problem)
            remedies
        }
        if isBesideTransport {
            ViewThatFits(in: .horizontal) {
                line
                VStack(alignment: .leading, spacing: 2) {
                    reason(problem)
                    remedies
                }
                // スライダーの高さに合わせて文字が縮むのを防ぐ。
                .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            line
        }
    }

    private func reason(_ problem: AudioProblem) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(problem.message).lineLimit(1).minimumScaleFactor(0.7)
        }
        .font(.callout)
        .help("この音源を再生できません：\(problem.message)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("この音源を再生できません：\(problem.message)")
    }

    private var remedies: some View {
        HStack(spacing: 12) {
            Button("再試行") { if let track = playback.track { library.selectTrack(track) } }
            Button("Finderに表示") { library.revealInFinder(playback.track.map { [MeetingFileKind($0)] } ?? []) }
        }
        .font(.callout)
        .buttonStyle(.link)
        .fixedSize()
    }
}

/// 選んだ項目で幅が変わらないメニュー。いちばん長い表示の幅を先に取る。
private struct SteadyMenu<Items: View>: View {
    let title: String
    let titles: [String]
    @ViewBuilder let items: Items

    var body: some View {
        Menu {
            items
        } label: {
            ZStack(alignment: .leading) {
                ForEach(titles, id: \.self) { Text($0).hidden() }
                Text(title)
            }
            .monospacedDigit()
        }
        // 標準の形は、表示の文字だけを取り出して枠の幅を決める。ボタンの形なら、上の配置の幅になる。
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .fixedSize()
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
