import AVFoundation
import MinutesCore

package enum AudioReadError: Error, Sendable, Equatable {
    case cannotOpen
    case unsupportedFormat
    case readFailed
    case conversionFailed
}

/// 音声ファイルを、モデルに渡す形（16kHz・モノラル・Float）で読む。
///
/// 1 時間の 16kHz の音声は 1 本で約 230MB になるので、ファイルを少しずつ読みながら 1 本の配列に詰め、
/// 途中で写しを作らない。
package enum AudioFileReader {
    /// 一度に読む枠の数（1 秒あまり）。
    private static let chunkFrames: AVAudioFrameCount = 16_384

    /// モデルに渡す形で読む。チャンネルが複数なら平均する。
    /// 16kHz でなければ `AVAudioConverter` で変える。
    package static func readModelAudio(_ url: URL) throws(AudioReadError) -> [Float] {
        try decode(url).samples
    }

    package static func decode(_ url: URL) throws(AudioReadError) -> DecodedAudio {
        let file = try open(url)
        let format = file.processingFormat
        if Int(format.sampleRate) == ModelAudio.sampleRate {
            return DecodedAudio(
                samples: try readMono(file, maxFrames: file.length),
                matchesEchoInput: format.channelCount == 1 && format.sampleRate == Double(ModelAudio.sampleRate))
        }
        return DecodedAudio(samples: try readResampled(file), matchesEchoInput: false)
    }

    /// 先頭の `maxSeconds` 秒を、最初のチャンネルだけ、ファイルの標本化周波数のまま読む
    /// （エコーの判定用）。
    package static func readPrefix(_ url: URL, maxSeconds: Double) throws(AudioReadError) -> (
        samples: [Float], sampleRate: Int
    ) {
        let file = try open(url)
        let rate = Int(file.processingFormat.sampleRate)
        guard rate > 0 else { throw .unsupportedFormat }
        let wanted = AVAudioFramePosition(min(Double(file.length), maxSeconds * Double(rate)))
        return (try readFirstChannel(file, maxFrames: wanted), rate)
    }

    /// 長さ（標本の数）だけを見る。中身の判定（`UsableTracks`）に使う。
    package static func frameCount(_ url: URL) throws(AudioReadError) -> AVAudioFramePosition {
        try open(url).length
    }

    private static func open(_ url: URL) throws(AudioReadError) -> AVAudioFile {
        do {
            return try AVAudioFile(forReading: url)
        } catch {
            throw .cannotOpen
        }
    }

    private static func readMono(_ file: AVAudioFile, maxFrames: AVAudioFramePosition) throws(AudioReadError) -> [Float]
    {
        try readChunks(file, maxFrames: maxFrames) { buffer, channels, frames, out in
            if channels.count == 1 {
                out.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: frames))
                return
            }
            let scale = 1 / Float(channels.count)
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in channels { sum += channel[frame] }
                out.append(sum * scale)
            }
        }
    }

    private static func readFirstChannel(_ file: AVAudioFile, maxFrames: AVAudioFramePosition) throws(AudioReadError)
        -> [Float]
    {
        try readChunks(file, maxFrames: maxFrames) { _, channels, frames, out in
            out.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: frames))
        }
    }

    /// ファイルの処理形式（Float32・非インターリーブ）で少しずつ読み、`body` で 1 本の配列に詰める。
    private static func readChunks(
        _ file: AVAudioFile,
        maxFrames: AVAudioFramePosition,
        body: (AVAudioPCMBuffer, [UnsafeMutablePointer<Float>], Int, inout [Float]) -> Void
    ) throws(AudioReadError) -> [Float] {
        let format = file.processingFormat
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved, format.channelCount > 0 else {
            throw .unsupportedFormat
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else { throw .readFailed }
        var out: [Float] = []
        out.reserveCapacity(Int(max(0, maxFrames)))
        var remaining = maxFrames
        while remaining > 0 {
            let wanted = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), remaining))
            do {
                try file.read(into: buffer, frameCount: wanted)
            } catch {
                throw .readFailed
            }
            let frames = Int(buffer.frameLength)
            guard frames > 0, let data = buffer.floatChannelData else { break }
            let channels = (0..<Int(format.channelCount)).map { data[$0] }
            body(buffer, channels, frames, &out)
            remaining -= AVAudioFramePosition(frames)
        }
        return out
    }

    /// 16kHz でない音声を変える（コマンド版で、録音以外のファイルを渡されたとき）。
    private static func readResampled(_ file: AVAudioFile) throws(AudioReadError) -> [Float] {
        let target = AudioFormats.model()
        guard let converter = AVAudioConverter(from: file.processingFormat, to: target),
            let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames)
        else { throw .conversionFailed }
        let ratio = target.sampleRate / file.processingFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(chunkFrames) * ratio) + 1_024
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outputCapacity) else {
            throw .conversionFailed
        }
        var out: [Float] = []
        out.reserveCapacity(Int(Double(file.length) * ratio) + 1_024)
        var inputDone = false
        var readFailed = false
        while true {
            output.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                // ファイルの終わりで read を呼ぶと例外になるので、残りを先に確かめる。
                let remaining = file.length - file.framePosition
                if inputDone || remaining <= 0 {
                    inputDone = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(
                        into: input, frameCount: AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), remaining)))
                } catch {
                    readFailed = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if input.frameLength == 0 {
                    inputDone = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }
            if let samples = output.floatChannelData?[0], output.frameLength > 0 {
                out.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
            }
            if readFailed { throw .readFailed }
            switch status {
            case .haveData, .inputRanDry: continue
            case .endOfStream: return out
            case .error: throw .conversionFailed
            @unknown default: throw .conversionFailed
            }
        }
    }
}
