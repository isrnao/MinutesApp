import AVFoundation
import MinutesCore

/// 相手側の音を、機器の実際の周波数から 16kHz に変換する。
///
/// 実際の周波数は測った値なので、同じ機器でも 48,000.0〜48,000.6 Hz のように細かく揺れる。揺れのたびに変換器を
/// 作り直すと、変換器の中に残っていた音がそのつど落ちて、録音が少しずつ短くなる。周波数が本当に変わったとき
/// （通話用の Bluetooth の 24kHz など）だけ作り直す。
struct TapResampler {
    private var converter: AVAudioConverter?

    /// 機器を作り直したときに呼ぶ。前の機器の音を引き継がない。
    mutating func reset() { converter = nil }

    mutating func convert(_ samples: [Float], measuredRate: Double) -> ConvertedAudio {
        let rate = Self.rate(for: measuredRate, current: converter?.inputFormat.sampleRate)
        let failed = ConvertedAudio.failed(
            frames: ConvertedAudio.outputFrames(inputFrames: samples.count, inputRate: rate))
        if converter?.inputFormat.sampleRate != rate {
            guard let input = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return failed }
            converter = AVAudioConverter(from: input, to: AudioFormats.model())
        }
        guard let converter else { return failed }
        return Self.convert(samples, with: converter, failed: failed)
    }

    /// 測った値に当たる、変換に使う周波数。今の周波数との差が揺れの範囲なら変えない。
    /// 変えるときは、よくある周波数の近くならその値にする（始まりの測った値のずれを、最後まで持ち越さない）。
    static func rate(for measured: Double, current: Double?) -> Double {
        func isNear(_ rate: Double) -> Bool { abs(measured - rate) <= rate * Tuning.tapRateTolerance }
        if let current, isNear(current) { return current }
        return commonRates.first(where: isNear) ?? measured
    }

    private static let commonRates: [Double] = [
        8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000,
    ]

    /// 変換器の状態を呼び出しをまたいで保つ（1 回目だけ `.haveData`、あとは `.noDataNow`）。
    private static func convert(
        _ samples: [Float], with converter: AVAudioConverter, failed: ConvertedAudio
    ) -> ConvertedAudio {
        guard
            let input = AVAudioPCMBuffer(
                pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return failed }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            input.floatChannelData?[0].update(from: base, count: samples.count)
        }
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        guard
            let output = AVAudioPCMBuffer(
                pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(Double(samples.count) * ratio) + 16)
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
            return input
        }
        guard error == nil, let channel = output.floatChannelData?[0] else { return failed }
        // 0 標本は、変換器が次の入力を待っている正常な状態。
        guard output.frameLength > 0 else { return .waiting }
        return .samples(Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength))))
    }
}
