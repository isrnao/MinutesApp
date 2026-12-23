import AVFoundation
import Foundation
import MinutesCore
import Testing

@testable import MinutesAudio

@Suite(.serialized) struct AudioFileReaderTests {
    /// 一時フォルダに、指定の周波数・チャンネル数の WAV（16bit）を書く。
    private func writeWAV(sampleRate: Double, channels: [[Float]]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("minutes-test-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels.count, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let format = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: AVAudioChannelCount(channels.count),
                interleaved: false))
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(channels[0].count)))
        buffer.frameLength = AVAudioFrameCount(channels[0].count)
        for (index, samples) in channels.enumerated() {
            for (frame, value) in samples.enumerated() { buffer.floatChannelData![index][frame] = value }
        }
        try file.write(from: buffer)
        return url
    }

    @Test func readsMono16kInChunksWithoutLosingSamples() throws {
        let samples = (0..<40_000).map { Float(sin(Double($0) * 0.01) * 0.5) }
        let url = try writeWAV(sampleRate: 16_000, channels: [samples])
        defer { try? FileManager.default.removeItem(at: url) }
        let decoded = try AudioFileReader.decode(url)
        #expect(decoded.matchesEchoInput)
        let read = decoded.samples
        #expect(read.count == samples.count)
        // 16bit に丸めた分だけずれる。
        #expect(zip(read, samples).allSatisfy { abs($0 - $1) < 1e-4 })
    }

    @Test func averagesChannels() throws {
        let left = [Float](repeating: 0.5, count: 1_000)
        let right = [Float](repeating: -0.25, count: 1_000)
        let url = try writeWAV(sampleRate: 16_000, channels: [left, right])
        defer { try? FileManager.default.removeItem(at: url) }
        let decoded = try AudioFileReader.decode(url)
        #expect(!decoded.matchesEchoInput)
        let read = decoded.samples
        #expect(read.count == 1_000)
        #expect(abs(read[500] - 0.125) < 1e-3)
        let prefix = try AudioFileReader.readPrefix(url, maxSeconds: 0.03)
        #expect(prefix.sampleRate == 16_000)
        #expect(prefix.samples.count == 480)
        #expect(abs(prefix.samples[0] - 0.5) < 1e-3)  // 最初のチャンネルだけ
    }

    @Test func resamples48kTo16k() throws {
        let samples = (0..<48_000).map { Float(sin(Double($0) * 2 * .pi * 440 / 48_000) * 0.5) }
        let url = try writeWAV(sampleRate: 48_000, channels: [samples])
        defer { try? FileManager.default.removeItem(at: url) }
        let decoded = try AudioFileReader.decode(url)
        #expect(!decoded.matchesEchoInput)
        let read = decoded.samples
        #expect(abs(read.count - 16_000) < 200)
    }

    @Test func missingFileFails() {
        #expect(throws: AudioReadError.cannotOpen) {
            try AudioFileReader.readModelAudio(URL(fileURLWithPath: "/nonexistent/minutes.wav"))
        }
    }
}
