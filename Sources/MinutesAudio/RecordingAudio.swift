import AVFoundation
import MinutesCore

/// 自前の 16 kHz モノラル録音の仕上げ。波形は 4 秒ずつ、エコーの判定は 20 ms に 1 個だけ保持する。
package enum RecordingAudio {
    private static let block = ModelAudio.sampleRate * 4

    private final class Track {
        let frames: Int
        private let file: AVAudioFile
        private let buffer: AVAudioPCMBuffer

        init(_ url: URL) throws {
            file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            guard format.channelCount == 1, format.sampleRate == Double(ModelAudio.sampleRate),
                format.commonFormat == .pcmFormatFloat32, file.length >= 0,
                let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block))
            else { throw AudioReadError.unsupportedFormat }
            buffer = pcm
            frames = Int(file.length)
        }

        func rewind() { file.framePosition = 0 }

        /// 常に順に読む。先頭の無音はエコー判定を終えてから足す。
        func read(at time: Int, padding: Int = 0, gate: AudioMixing.EchoGate? = nil) throws -> [Float] {
            let prefix = min(block, max(0, padding - time))
            let start = max(0, time - padding)
            let count = min(block - prefix, frames - start)
            guard count > 0 else { return [Float](repeating: 0, count: prefix) }
            try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
            guard buffer.frameLength == count, let channel = buffer.floatChannelData?[0] else {
                throw AudioReadError.readFailed
            }
            var samples = Array(UnsafeBufferPointer(start: channel, count: count))
            gate?.suppress(&samples, from: start)
            if prefix > 0 { samples.insert(contentsOf: repeatElement(0, count: prefix), at: 0) }
            return samples
        }
    }

    package static func mix(app: URL, mic: URL, output: URL, micDelay: Double) throws {
        let manager = FileManager.default
        let a = manager.fileExists(atPath: app.path) ? try Track(app) : nil
        let b = manager.fileExists(atPath: mic.path) ? try Track(mic) : nil
        let appFrames = a?.frames ?? 0
        let micFrames = b?.frames ?? 0
        guard max(appFrames, micFrames) > 0 else { throw AudioReadError.readFailed }
        let layout = AudioMixing.Layout(
            appFrames: appFrames, micFrames: micFrames, sampleRate: ModelAudio.sampleRate, micDelay: micDelay)
        var gate: AudioMixing.EchoGate?
        if let a, micFrames > 0 {
            gate = AudioMixing.EchoGate(layout)
            for time in stride(from: 0, to: appFrames, by: block) {
                gate?.analyze(try a.read(at: time), from: time)
            }
            a.rewind()
        }
        try write(to: output) { writer in
            let frames = max(appFrames + layout.appPadding, micFrames + layout.micPadding)
            for time in stride(from: 0, to: frames, by: block) {
                let left = try a?.read(at: time, padding: layout.appPadding) ?? []
                let right = try b?.read(at: time, padding: layout.micPadding, gate: gate) ?? []
                try AudioMixing.mixTracks(left, right).withUnsafeBufferPointer { try writer.append($0) }
            }
        }
    }

    package static func prependSilence(to url: URL, seconds: Double) throws {
        let track = try Track(url)
        try write(to: url) { writer in
            try writer.appendSilence(frames: Int((seconds * Double(ModelAudio.sampleRate)).rounded()))
            for time in stride(from: 0, to: track.frames, by: block) {
                try track.read(at: time).withUnsafeBufferPointer { try writer.append($0) }
            }
        }
    }

    private static func write(to url: URL, body: (StreamingWAVWriter) throws -> Void) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).wav")
        let manager = FileManager.default
        defer { try? manager.removeItem(at: temporary) }
        let writer = try StreamingWAVWriter(url: temporary, checkpoint: false)
        try body(writer)
        try writer.close()
        if manager.fileExists(atPath: url.path) {
            _ = try manager.replaceItemAt(url, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: url)
        }
    }
}
