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

    /// 前の版の録音中に落ちても、更新した後の起動で拾い直す。
    @Test func recoversRecordingFromTheFormerVersion() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try crashedRecording("定例")
        for (url, former) in [(files.app, "_app.wav"), (files.mic, "_mic.wav"), (files.marker, "_recording.marker")] {
            try FileManager.default.moveItem(at: url, to: directory.appendingPathComponent("定例" + former))
        }
        let recovered = try #require(RecordingRecovery.recover(in: directory).first)
        #expect(recovered.files.app.lastPathComponent == "定例_app.wav")
        #expect(try AudioFileReader.readModelAudio(recovered.files.mix).count == 32_000)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("定例_mix.wav").path))
        #expect(!FileManager.default.fileExists(atPath: files.mix.path))
    }

    /// 前の版が覚えた声と処理時間の記録を、名前を替えて使い続ける。前のファイルは残さない。
    @Test func formerDataFilesAreRenamedOnce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let speakers = directory.appendingPathComponent("speakers.json")
        let timing = directory.appendingPathComponent("stage_timing.jsonl")
        try await SpeakerStore(url: speakers).save([KnownVoice(name: "佐藤")])
        try Data("{}\n".utf8).write(to: timing)
        // 読むだけなら、前の名前のまま使う（動いているほかの版のファイルを動かさない）。
        #expect(try await PipelineConfiguration.speakers(in: directory).load().map(\.name) == ["佐藤"])
        #expect(PipelineConfiguration.stageTimingURL(in: directory) == timing)
        #expect(FileManager.default.fileExists(atPath: speakers.path))

        PipelineConfiguration.renameFormerDataFiles(in: directory)
        #expect(try await PipelineConfiguration.speakers(in: directory).load().map(\.name) == ["佐藤"])
        #expect(PipelineConfiguration.stageTimingURL(in: directory).lastPathComponent == "processing_times.jsonl")
        #expect(
            Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
                == ["voices.json", "processing_times.jsonl"])
        // 今のファイルがあれば、前の名前のファイルで上書きしない。
        try await SpeakerStore(url: speakers).save([KnownVoice(name: "田中")])
        PipelineConfiguration.renameFormerDataFiles(in: directory)
        #expect(try await PipelineConfiguration.speakers(in: directory).load().map(\.name) == ["佐藤"])
        #expect(FileManager.default.fileExists(atPath: speakers.path))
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

    @Test func setupFailuresAreDistinguishedAndDoNotLeaveAMarker() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard #available(macOS 14.2, *) else { return }

        let folderBlock = directory.appendingPathComponent("blocked")
        try Data("x".utf8).write(to: folderBlock)
        #expect(throws: CaptureError.folderUnavailable) {
            try RecordingSession(
                id: UUID(), directory: folderBlock, name: "folder", title: "会議", appName: "架空",
                target: .outputs([1]), startedAt: Date())
        }

        let markerName = "marker"
        let markerFiles = RecordingFiles(directory: directory, name: markerName)
        try FileManager.default.createDirectory(at: markerFiles.marker, withIntermediateDirectories: true)
        #expect(throws: CaptureError.markerUnwritable) {
            try RecordingSession(
                id: UUID(), directory: directory, name: markerName, title: "会議", appName: "架空",
                target: .outputs([1]), startedAt: Date())
        }
        #expect(!FileManager.default.fileExists(atPath: markerFiles.app.path))

        let lockName = "lock"
        let lockFiles = RecordingFiles(directory: directory, name: lockName)
        #expect(throws: CaptureError.lockUnavailable) {
            try RecordingSession(
                id: UUID(), directory: directory, name: lockName, title: "会議", appName: "架空",
                target: .outputs([1]), startedAt: Date(), openLease: { _ in nil })
        }
        #expect(!FileManager.default.fileExists(atPath: lockFiles.marker.path))
        #expect(!FileManager.default.fileExists(atPath: lockFiles.app.path))

        let wavName = "wav"
        let wavFiles = RecordingFiles(directory: directory, name: wavName)
        try FileManager.default.createDirectory(at: wavFiles.app, withIntermediateDirectories: true)
        #expect(throws: CaptureError.wavUnwritable) {
            try RecordingSession(
                id: UUID(), directory: directory, name: wavName, title: "会議", appName: "架空",
                target: .outputs([1]), startedAt: Date())
        }
        #expect(!FileManager.default.fileExists(atPath: wavFiles.marker.path))
        #expect(!FileManager.default.fileExists(atPath: wavFiles.mic.path))

        #expect(RecordingRecovery.recover(in: directory).isEmpty)
    }

    @Test func micStartingFirstPadsTheAppTrack() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("x_相手側.wav")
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
        #expect(deps.template.contains("{言語}"))
        #expect(deps.template.contains("議事録"))
        config.templateURL = directory.appendingPathComponent("missing.md")
        #expect(throws: CompositionError.templateUnreadable) { try Composition.dependencies(config) }
        let bench = try Composition.dependencies(config, generateMinutes: false)
        #expect(bench.template.isEmpty)
        #expect(bench.writer == nil)
    }
}
