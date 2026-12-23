import Foundation
import MinutesAudio
import MinutesCore
import MinutesPipeline
import Testing

@testable import MinutesRuntime

@Suite struct RecordingRecoveryTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "minutes-recovery-\(UUID().uuidString)")

    /// 落ちた録音を真似る: 見出しが 0 バイトのままの 2 本と、目印。
    private func crashedRecording(_ name: String) throws -> RecordingFiles {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = RecordingFiles(directory: directory, name: name)
        for url in [files.app, files.mic] {
            var data = StreamingWAVWriter.header(dataBytes: 0, sampleRate: 16_000)
            data.append(Data(repeating: 0x08, count: 64_000))
            try data.write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -120)], ofItemAtPath: url.path)
        }
        try Data().write(to: files.marker)
        return files
    }

    @Test func recoversCrashedRecordingIntoMixAndSidecar() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try crashedRecording("20261210_0930_定例_aaaaaaaa")
        let recovered = RecordingRecovery.recover(in: directory)
        #expect(recovered.count == 1)
        #expect(FileManager.default.fileExists(atPath: files.marker.path))
        #expect(RecordingRecovery.recover(in: directory).first?.id == recovered.first?.id)
        #expect(try AudioFileReader.readModelAudio(files.app).count == 32_000)
        #expect(try AudioFileReader.readModelAudio(files.mix).count == 32_000)
        #expect(RecordingMetadata(contentsOf: files.meta)?.micDelaySeconds == 0)
    }

    @Test func skipsRecordingStillBeingWritten() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try crashedRecording("live")
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: files.app.path)
        #expect(RecordingRecovery.recover(in: directory).isEmpty)
        #expect(FileManager.default.fileExists(atPath: files.marker.path))
    }

    @Test func retryOnlyRecoversUnchangedCandidatesAndSkipsLockedRecordings() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let interrupted = try crashedRecording("interrupted")
        let live = try crashedRecording("live")
        let locked = try crashedRecording("locked")
        let lease = try #require(try FileLease(at: locked.marker, create: false))
        defer { withExtendedLifetime(lease) {} }
        for files in [interrupted, live] {
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: files.app.path)
        }
        let first = RecordingRecovery.scan(in: directory, now: now)
        #expect(first.recordings.isEmpty)
        #expect(first.deferred.count == 2)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(1)], ofItemAtPath: live.mic.path)
        let other = try crashedRecording("other")
        let retry = RecordingRecovery.scan(in: directory, now: now.addingTimeInterval(40), retry: first.deferred)
        #expect(retry.recordings.map(\.files) == [interrupted])
        for files in [live, locked, other] {
            #expect(!FileManager.default.fileExists(atPath: files.mix.path))
        }
    }

    @Test func micStartingFirstPadsTheAppTrack() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("x_app.wav")
        let writer = try StreamingWAVWriter(url: url)
        try [Float](repeating: 0.5, count: 1_600).withUnsafeBufferPointer { try writer.append($0) }
        try writer.close()
        if #available(macOS 14.2, *) {
            #expect(try RecordingSession.prependSilence(to: url, seconds: 0.25))
            let samples = try AudioFileReader.readModelAudio(url)
            #expect(samples.count == 1_600 + 4_000)
            #expect(samples[3_999] == 0)
            #expect(samples[4_000] > 0.4)
        }
    }

    @Test func finishedRecordingSurvivesQueueFailureAndAcknowledgesSuccessfulSave() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try crashedRecording("handoff")
        let id = UUID()
        try Data(id.uuidString.utf8).write(to: files.marker)
        let recording = try #require(RecordingRecovery.recover(in: directory).first)
        #expect(recording.id == id)
        let file = directory.appendingPathComponent("jobs.json")
        try Data("invalid".utf8).write(to: file)
        let config = PipelineConfiguration(
            pack: ModelPack(root: directory), outputRoot: directory.appendingPathComponent("out"),
            dataDirectory: directory)
        let dependencies = try Composition.dependencies(config, generateMinutes: false)
        let queue = JobQueue(fileURL: file, runner: JobRunner(dependencies: dependencies))
        #expect(await recording.enqueue(in: queue) == false)
        #expect(FileManager.default.fileExists(atPath: files.marker.path))
        try FileManager.default.removeItem(at: file)
        #expect(await recording.enqueue(in: queue))
        #expect(!FileManager.default.fileExists(atPath: files.marker.path))
        #expect(await recording.enqueue(in: queue))
        #expect(await queue.snapshot.count == 1)
        await queue.stop()
    }

    @Test func builtInTemplateAndBenchmarkAreIndependent() throws {
        var config = PipelineConfiguration(outputRoot: directory, dataDirectory: directory)
        let deps = try Composition.dependencies(config)
        #expect(deps.template.contains("{LANGUAGE}"))
        #expect(deps.template.contains("議事録"))
        config.templateURL = directory.appendingPathComponent("missing.md")
        #expect(throws: CompositionError.templateUnreadable) { try Composition.dependencies(config) }
        let bench = try Composition.dependencies(config, generateMinutes: false)
        #expect(bench.template.isEmpty)
        #expect(bench.writer == nil)
    }
}
