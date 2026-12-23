import Foundation
import MinutesAudio
import MinutesCore
import Testing

@Suite(.serialized) struct RecordingAudioTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func write(_ samples: [Float], to url: URL) throws {
        let writer = try StreamingWAVWriter(url: url)
        try samples.withUnsafeBufferPointer { try writer.append($0) }
        try writer.close()
    }

    @Test(arguments: [0.0, 0.125, -0.125, 0.01999, -0.01999, 4.013, -4.013, 35, -35])
    func matchesBatchAcrossBoundaries(delay: Double) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appendingPathComponent("app.wav")
        let mic = directory.appendingPathComponent("mic.wav")
        let expected = directory.appendingPathComponent("expected.wav")
        let actual = directory.appendingPathComponent("actual.wav")
        var samples = [Float](repeating: 0.005, count: 131_801)
        for index in [0, 63_980, 64_640, 128_000, 131_720] { samples[index] = 0.9 }
        try write(samples, to: app)
        try write((0..<130_173).map { Float($0 % 89 - 44) / 50 }, to: mic)
        let reference = try AudioMixing.mix(
            app: AudioFileReader.readModelAudio(app), mic: AudioFileReader.readModelAudio(mic),
            sampleRate: 16_000, micDelay: delay)
        try write(reference, to: expected)
        try RecordingAudio.mix(app: app, mic: mic, output: actual, micDelay: delay)
        #expect(try Data(contentsOf: actual) == Data(contentsOf: expected))
    }

    @Test func missingEmptyAndCorruptTrack() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appendingPathComponent("app.wav")
        let mic = directory.appendingPathComponent("mic.wav")
        let mix = directory.appendingPathComponent("mix.wav")
        try write([Float](repeating: 0.3, count: 70_017), to: app)
        try RecordingAudio.mix(app: app, mic: mic, output: mix, micDelay: 0)
        let previous = try Data(contentsOf: mix)
        #expect(previous.count == 44 + 70_017 * 2)
        try write([], to: mic)
        try RecordingAudio.mix(app: app, mic: mic, output: mix, micDelay: 0)
        #expect(try Data(contentsOf: mix) == previous)
        try Data("invalid".utf8).write(to: mic)
        #expect(throws: (any Error).self) { try RecordingAudio.mix(app: app, mic: mic, output: mix, micDelay: 0) }
        #expect(try Data(contentsOf: mix) == previous)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 3)
    }

    @Test func padsLongTrackWithoutChangingQuantization() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appendingPathComponent("app.wav")
        let expected = directory.appendingPathComponent("expected.wav")
        try write((0..<144_713).map { Float($0 % 71 - 35) / 36 }, to: app)
        try write([Float](repeating: 0, count: 2001) + AudioFileReader.readModelAudio(app), to: expected)
        try RecordingAudio.prependSilence(to: app, seconds: 2000.8 / 16_000)
        #expect(try Data(contentsOf: app) == Data(contentsOf: expected))
    }
}
