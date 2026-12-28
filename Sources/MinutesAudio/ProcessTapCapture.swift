import AVFoundation
import CoreAudio
import Foundation
import MinutesCore
import os

package enum CaptureError: Error, Sendable, Equatable {
    /// どのプロセスも Core Audio のオブジェクトに変えられない（終わった）。
    case noProcess
    /// システムオーディオ録音の許可が無い（-12988）。
    case permissionDenied
    case coreAudio(OSStatus)
    case noInputDevice
    case unsupportedFormat
}

/// 会議アプリの音（相手側）を、Core Audio のプロセスタップで取り、16kHz・モノラルにして WAV に書く。
///
/// - 作り方: 対象のプロセスを `CATapDescription(stereoMixdownOfProcesses:)` でタップし、既定の出力機器を主にした
///   非公開の集約デバイスに載せ、IOProc（ブロック版、直列のキュー）で受け取る。音は最後のバッファーから取る
///   （出力機器に入力もあると、先頭はその機器のマイクになる）。
/// - 機器の組み立て・片付けは `controlQueue`、IOProc の変換は `ioQueue`、書き込みは `CaptureOutput` で行う。
///   IOProc を受けるキューの上で `AudioDeviceStop` を呼ぶと、動いている IOProc を待って固まりうるため分ける。
/// - 既定の出力機器が変わったら、0.5 秒後に作り直す。作り直しの間の空白は 0 で埋める（`TimelineGapFiller`）。
///
/// `@unchecked Sendable`: 機器の値は `controlQueue` の上、受け取りの値は `ioQueue` の上でだけ読み書きする。
/// `controlQueue` から `ioQueue` へは sync で入ってよいが、逆はしない（待ち合いを作らない）。
@available(macOS 14.2, *)
package final class ProcessTapCapture: @unchecked Sendable {
    private let controlQueue = DispatchQueue(label: "local.llm-minutes.app.tap.control", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "local.llm-minutes.app.tap.io", qos: .userInteractive)
    private let output: CaptureOutput
    private let retry = CaptureRetry()
    private let pids: [pid_t]
    private let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "recording")

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var running = false
    /// ioQueue の上で使う、今の集約デバイス（周波数を読むため）。
    private var ioAggregateID = AudioObjectID(kAudioObjectUnknown)
    private var mono: [Float] = []

    package var firstBufferTime: Double? { ioQueue.sync { output.firstBufferTime } }
    package var longestSilenceSeconds: Double { ioQueue.sync { output.longestSilenceSeconds } }
    package var hasSound: Bool { ioQueue.sync { output.hasSound } }

    package init(pids: [pid_t], writer: StreamingWAVWriter) {
        self.pids = pids
        output = CaptureOutput(writer: writer)
    }

    package func start() throws(CaptureError) {
        var failure: CaptureError?
        controlQueue.sync {
            ioQueue.sync { running = true }
            do throws(CaptureError) {
                try build()
                watchOutputDevice()
            } catch {
                ioQueue.sync { running = false }
                failure = error
            }
        }
        if let failure { throw failure }
    }

    package func stop() {
        controlQueue.sync {
            retry.cancel()
            ioQueue.sync { running = false }
            unwatchOutputDevice()
            teardown()
        }
    }

    /// 両方の取り込みを停止してから呼ぶ。
    package func finishWriting() -> Bool { output.drain() }

    /// 作り直す（出力機器の変化・スリープからの復帰）。失敗したら少し待ってやり直す（0.3→0.6→1.2→2.0→2.0 秒）。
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
            failed: { [self] in logger.error("tap_rebuild_gave_up") })
    }

    // MARK: - 組み立て（controlQueue の上）

    private func build() throws(CaptureError) {
        let objects = pids.compactMap(Self.processObject(for:))
        guard !objects.isEmpty else { throw .noProcess }

        let description = CATapDescription(stereoMixdownOfProcesses: objects)
        description.uuid = UUID()
        description.name = "MinutesApp-tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var newTap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &newTap)
        guard tapStatus == noErr else {
            throw tapStatus == -12_988 ? .permissionDenied : .coreAudio(tapStatus)
        }
        tapID = newTap

        guard let outputUID = Self.defaultOutputUID() else {
            teardown()
            throw .coreAudio(kAudioHardwareUnknownPropertyError)
        }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MinutesApp-\(pids.first ?? 0)",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        var newAggregate = AudioObjectID(kAudioObjectUnknown)
        let aggregateStatus = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &newAggregate)
        guard aggregateStatus == noErr else {
            teardown()
            throw .coreAudio(aggregateStatus)
        }
        aggregateID = newAggregate

        var newProc: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&newProc, aggregateID, ioQueue) {
            [weak self] _, input, _, _, _ in
            self?.receive(input)
        }
        guard procStatus == noErr, let newProc else {
            teardown()
            throw .coreAudio(procStatus)
        }
        procID = newProc
        let device = aggregateID
        ioQueue.sync {
            ioAggregateID = device
            converter = nil
        }
        let startStatus = AudioDeviceStart(aggregateID, newProc)
        guard startStatus == noErr else {
            teardown()
            throw .coreAudio(startStatus)
        }
    }

    /// 止める順番: Stop → IOProc を消す → 集約デバイスを消す → タップを消す。
    private func teardown() {
        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        ioQueue.sync { ioAggregateID = AudioObjectID(kAudioObjectUnknown) }
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    // MARK: - 受け取り（ioQueue の上）

    private func receive(_ input: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard running, let buffer = buffers.last, let data = buffer.mData, buffer.mDataByteSize > 0 else { return }
        let channels = Int(max(1, buffer.mNumberChannels))
        let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
        guard frames > 0 else { return }
        let time = HostTime.continuousSeconds()
        let samples = data.assumingMemoryBound(to: Float.self)

        // チャンネルを平均してモノラルにする。
        mono.removeAll(keepingCapacity: true)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channels { sum += samples[frame * channels + channel] }
            mono.append(sum / Float(channels))
        }
        guard let converter = converterForCurrentRate() else { return }
        let converted = Self.convert(mono, with: converter)
        output.receive(converted, at: time)
    }

    /// 集約デバイスの実際の周波数から変換器を作る（HFP 中の誤った値を避けるため、nominal ではなく実際の値を読む）。
    private func converterForCurrentRate() -> AVAudioConverter? {
        let rate = Self.actualSampleRate(ioAggregateID) ?? 48_000
        if let converter, converter.inputFormat.sampleRate == rate { return converter }
        guard let input = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
            let made = AVAudioConverter(from: input, to: AudioFormats.model())
        else { return nil }
        converter = made
        inputFormat = input
        return made
    }

    /// 変換器の状態を呼び出しをまたいで保つ（1 回目だけ `.haveData`、あとは `.noDataNow`）。
    static func convert(_ samples: [Float], with converter: AVAudioConverter) -> [Float] {
        guard
            let input = AVAudioPCMBuffer(
                pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return [] }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            input.floatChannelData?[0].update(from: base, count: samples.count)
        }
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        guard
            let output = AVAudioPCMBuffer(
                pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(Double(samples.count) * ratio) + 16)
        else { return [] }
        var fed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, let channel = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    // MARK: - 出力機器の変化

    private func watchOutputDevice() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // 機器の切り替えは少し落ち着くのを待ってから作り直す（0.5 秒）。
            guard let capture = self else { return }
            capture.controlQueue.asyncAfter(deadline: .now() + 0.5) { [weak capture] in capture?.rebuild() }
        }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, listener)
        outputListener = listener
    }

    private func unwatchOutputDevice() {
        guard let listener = outputListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, listener)
        outputListener = nil
    }

    // MARK: - Core Audio の値

    static func processObject(for pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var qualifier = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &qualifier, &size,
            &object)
        guard status == noErr, object != kAudioObjectUnknown else { return nil }
        return object
    }

    static func defaultOutputUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
                == noErr
        else { return nil }
        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    static func actualSampleRate(_ device: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyActualSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0 { return rate }
        address.mSelector = kAudioDevicePropertyNominalSampleRate
        if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0 { return rate }
        return nil
    }
}

/// スリープ中も進む時計（`mach_continuous_time`）の秒。2 本のずれと、空白の埋め方に使う。
package enum HostTime {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    package static func continuousSeconds() -> Double {
        let ticks = mach_continuous_time()
        return Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
}
