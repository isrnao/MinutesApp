import AVFoundation
import MinutesPipeline
import Observation

/// 名前付けの画面の試聴。録音のファイルの一部を、写しを作らずにそのまま再生する（会議の音声を一時ファイルに残さない）。
@Observable
final class SnippetPlayer {
    /// 再生中のラベル（ボタンの表示を切り替える）。
    private(set) var playingLabel: String?
    /// 会議を録音している間は、試聴の音が録音に入るので鳴らさない。
    private(set) var isRecording = false
    /// 会議の録音の再生と音を重ねないよう、試聴の直前に呼ぶ。
    @ObservationIgnored var willPlay: (() -> Void)?
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    /// 再生を始めるたびに増やす。前の再生の終わりの知らせで、今の再生の表示を消さないため。
    private var generation = 0

    /// 同じラベルなら止める。違うラベルなら、前を止めてから再生する。
    func toggle(label: String, source: SpeakerSampleSource) {
        if playingLabel == label {
            stop()
            return
        }
        stop()
        guard !isRecording else { return }
        willPlay?()
        do {
            let file = try AVAudioFile(forReading: source.url)
            let rate = file.processingFormat.sampleRate
            let startFrame = AVAudioFramePosition(source.start * rate)
            let frames = AVAudioFrameCount(max(0, (source.end - source.start) * rate))
            guard frames > 0, startFrame < file.length else { return }
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
            try engine.start()
            generation += 1
            let current = generation
            node.scheduleSegment(file, startingFrame: startFrame, frameCount: frames, at: nil) { [weak self] in
                // 再生の終わりは別のスレッドで知らされるので、メインに戻して表示を消す。
                Task { @MainActor in
                    guard let self, self.generation == current else { return }
                    self.stop()
                }
            }
            node.play()
            self.engine = engine
            self.node = node
            playingLabel = label
        } catch {
            stop()
        }
    }

    /// 録音の準備を始める前に呼ぶ。
    func setRecording(_ recording: Bool) {
        if recording { stop() }
        if recording != isRecording { isRecording = recording }
    }

    func stop() {
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        playingLabel = nil
    }
}
