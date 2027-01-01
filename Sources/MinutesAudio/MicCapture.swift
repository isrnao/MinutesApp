import AVFoundation
import CoreAudio
import Foundation
import MinutesCore
import os

/// マイクを AVAudioEngine で取り、16kHz・モノラルにして WAV に書く。
///
/// - 機器や形式が変わったら（`AVAudioEngineConfigurationChange`・既定の入力機器の変化）、エンジンを作り直す。
///   同じ形式のまま動いていれば作り直さない（毎秒何回も作り直す嵐を防ぐ）。
/// - 多チャンネルの入力（音声処理アレイなど）は、最初のチャンネルだけを使い（暗黙のダウンミックスが無音を出すため）、
///   決まった倍率で大きくする（`MultiChannelMicBoost`）。
/// - 何も知らされないまま音が届かなくなったら作り直す（`MicArrivals`）。作り直しの間の空白は 0 で埋める。
///
/// エンジンの組み立て・片付けは `controlQueue`、変換は `ioQueue`、書き込みは `CaptureOutput` で行う。
///
/// `@unchecked Sendable`: エンジンの値は `controlQueue` の上、受け取りの値は `ioQueue` の上でだけ読み書きする。
/// `controlQueue` から `ioQueue` へは sync で入ってよいが、逆はしない。
package final class MicCapture: @unchecked Sendable {
    private let controlQueue = DispatchQueue(label: "local.llm-minutes.app.mic.control", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "local.llm-minutes.app.mic.io", qos: .userInteractive)
    private let output: CaptureOutput
    private let clock: RecordingClock
    private let retry = CaptureRetry()
    private let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "recording")

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var tapFormat: AVAudioFormat?
    private var running = false
    private var observers: [any NSObjectProtocol] = []
    private var inputListener: AudioObjectPropertyListenerBlock?
    private var arrivalTimer: (any DispatchSourceTimer)?
    /// 受け取る側（ioQueue）が書き、見張り（controlQueue）と画面が読む。
    private let arrivals = OSAllocatedUnfairLock(initialState: MicArrivals(at: .now))
    private var boost: MultiChannelMicBoost?

    package var longestSilenceSeconds: Double { ioQueue.sync { output.longestSilenceSeconds } }
    package var isFailingToSave: Bool { output.isFailingToSave }
    /// 作り直しを打ち切ったままか、作り直しても音が届かないままか。
    package var rebuildGaveUp: Bool { retry.gaveUp || arrivals.withLock { $0.isLost } }
    /// 録音のあいだに、一度でもそうなったか。
    package var rebuildInterrupted: Bool { retry.interrupted || arrivals.withLock { $0.wasLost } }

    package init(writer: StreamingWAVWriter, clock: RecordingClock) {
        self.clock = clock
        output = CaptureOutput(writer: writer)
    }

    package func start() throws(CaptureError) {
        let failure = OSAllocatedUnfairLock<CaptureError?>(initialState: nil)
        ioQueue.sync { running = true }
        let isReady = onControlQueue { [self] in
            do throws(CaptureError) {
                try build()
                watchInputDevice()
                watchArrivals()
            } catch {
                failure.withLock { $0 = error }
            }
        }
        guard isReady else {
            // 待つのはやめる。止まっていた操作が後から済んだら、そのまま片付ける。
            ioQueue.sync { running = false }
            controlQueue.async { [self] in close() }
            throw .deviceUnresponsive
        }
        if let failure = failure.withLock({ $0 }) {
            ioQueue.sync { running = false }
            throw failure
        }
    }

    package func stop() {
        ioQueue.sync { running = false }
        if !onControlQueue({ [self] in close() }) { logger.error("mic_unresponsive") }
    }

    /// 機器の操作を `controlQueue` で行い、終わるのを待つ。macOS の中で止まって戻らないことがあるので、待つ時間に上限を付ける
    /// （録音は画面を動かすスレッドから始める）。間に合わなければ false。
    private func onControlQueue(_ work: @escaping @Sendable () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        controlQueue.async {
            work()
            done.signal()
        }
        return done.wait(timeout: .now() + Tuning.microphoneSetupLimit) == .success
    }

    /// 両方の取り込みを停止してから呼ぶ。欠けた音があれば false。
    package func finishWriting() -> Bool {
        let saved = output.drain()
        return saved && !arrivals.withLock { $0.hasStopped }
    }

    /// 作り直す（スリープからの復帰など）。失敗したら 0.3→0.6→1.2→2.0→2.0 秒の間隔でやり直す。
    package func rebuild() {
        controlQueue.async { [self] in
            guard ioQueue.sync(execute: { running }) else { return }
            teardown()
            retryBuild()
        }
    }

    private func retryBuild() {
        retry.start(
            on: controlQueue, build: { [self] in try build() },
            failed: { [self] in logger.error("mic_rebuild_gave_up") })
    }

    // MARK: - 組み立て（controlQueue の上）

    private func build() throws(CaptureError) {
        guard AVCaptureDevice.default(for: .audio) != nil else { throw .noInputDevice }
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        // 0Hz・0ch は機器の切り替え中の一時的な状態。失敗にしてやり直す（そのまま付けると NSException で落ちる）。
        guard format.sampleRate > 0, format.channelCount > 0 else { throw .unsupportedFormat }
        guard let made = Self.makeConverter(from: format) else { throw .unsupportedFormat }
        let converterBox = ConverterBox(made)
        let isMultiChannel = format.channelCount > 2
        ioQueue.sync {
            converter = converterBox.converter
            boost = isMultiChannel ? MultiChannelMicBoost() : nil
        }
        if isMultiChannel { logger.notice("mic_multichannel channels=\(format.channelCount, privacy: .public)") }
        tapFormat = format
        engine.inputNode.installTap(onBus: 0, bufferSize: 4_096, format: format) { [weak self] buffer, _ in
            // 写してから非同期で渡す。ここで待つと、removeTap（止める・作り直す）と待ち合って固まりうる。
            guard let self else { return }
            let time = self.clock.now()
            guard let copy = Self.copy(buffer) else { return }
            let box = BufferBox(copy)
            self.ioQueue.async { self.receive(box.buffer, at: time) }
        }
        do {
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            throw .coreAudio(OSStatus((error as NSError).code))
        }
        self.engine = engine
        arrivals.withLock { $0.built(at: .now) }
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.configurationChanged()
        }
        observers.append(observer)
    }

    private func close() {
        retry.cancel()
        unwatch()
        teardown()
    }

    private func teardown() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        ioQueue.sync { converter = nil }
    }

    static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            guard let fromData = from.mData, let toData = to.mData else { continue }
            memcpy(toData, fromData, Int(min(from.mDataByteSize, to.mDataByteSize)))
        }
        return copy
    }

    /// 16kHz・モノラルへの変換器。ステレオ以外の多チャンネルは最初のチャンネルだけを使う。
    static func makeConverter(from format: AVAudioFormat) -> AVAudioConverter? {
        guard let converter = AVAudioConverter(from: format, to: AudioFormats.model()) else { return nil }
        if format.channelCount > 2 || (format.channelCount == 2 && format.channelLayout == nil) {
            converter.channelMap = [0]
        }
        return converter
    }

    private func configurationChanged() {
        controlQueue.async { [self] in
            guard ioQueue.sync(execute: { running }) else { return }
            // 同じ形式のまま動いていれば作り直さない。
            if let engine, engine.isRunning, let tapFormat,
                engine.inputNode.outputFormat(forBus: 0) == tapFormat
            {
                return
            }
            logger.info("mic_configuration_changed")
            teardown()
            retryBuild()
        }
    }

    // MARK: - 受け取り（ioQueue の上）

    private func receive(_ buffer: AVAudioPCMBuffer, at time: Double) {
        guard running, let converter else { return }
        arrivals.withLock { $0.arrived(at: .now) }
        switch Self.convert(buffer, with: converter) {
        case .samples(let samples):
            output.receive(boost?.apply(to: samples) ?? samples, at: time)
        case .waiting:
            break
        case .failed(let frames):
            output.receiveDropped(frames: frames, at: time)
        }
    }

    /// 変換の失敗と、変換器が次の入力を待つ状態を分ける。
    static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter) -> ConvertedAudio {
        let failed = ConvertedAudio.failed(
            frames: ConvertedAudio.outputFrames(
                inputFrames: Int(buffer.frameLength), inputRate: converter.inputFormat.sampleRate))
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        guard
            let output = AVAudioPCMBuffer(
                pcmFormat: converter.outputFormat,
                frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16)
        else { return failed }
        var fed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = output.floatChannelData?[0] else { return failed }
        guard output.frameLength > 0 else { return .waiting }
        return .samples(Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength))))
    }

    // MARK: - 音が届かなくなったとき

    private func watchArrivals() {
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.checkArrivals() }
        timer.activate()
        arrivalTimer = timer
    }

    private func checkArrivals() {
        // 組み立てをやり直している間は、その結果を待つ。
        guard engine != nil, arrivals.withLock({ $0.shouldRebuild(at: .now) }) else { return }
        logger.error("mic_stopped_arriving")
        teardown()
        retryBuild()
    }

    // MARK: - 既定の入力機器

    private func watchInputDevice() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.configurationChanged()
        }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, listener)
        inputListener = listener
    }

    private func unwatch() {
        arrivalTimer?.cancel()
        arrivalTimer = nil
        guard let listener = inputListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, listener)
        inputListener = nil
    }
}

/// キューへ渡すバッファーの包み。`@unchecked Sendable`: 写したバッファーで、渡したあとは受け取った側（queue）しか触らない。
private struct BufferBox: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
}

/// 変換器の包み。`@unchecked Sendable`: controlQueue で作り、ioQueue に渡したあとは ioQueue でしか使わない。
private struct ConverterBox: @unchecked Sendable {
    let converter: AVAudioConverter
    init(_ converter: AVAudioConverter) { self.converter = converter }
}
