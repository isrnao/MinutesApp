import AVFoundation
import MinutesCore

/// 音声の形の決まり。
package enum AudioFormats {
    /// モデルに渡す形（16kHz・モノラル・Float32・非インターリーブ）。
    package static func model() -> AVAudioFormat {
        // 引数は固定の正しい組み合わせなので、nil にはならない。nil なら SDK の不具合として止める。
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(ModelAudio.sampleRate),
                channels: 1,
                interleaved: false
            )
        else { preconditionFailure("16kHz モノラルの AVAudioFormat を作れない") }
        return format
    }
}
