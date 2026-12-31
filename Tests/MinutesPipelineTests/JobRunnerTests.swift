import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

// MARK: - 偽の部品（モデルも LLM も使わない）

struct FakeAudio: AudioLoading {
    /// テスト用の音声は samples が供給する。ファイルは入力の存在と移動だけを検査するためのもの。
    static func input(in directory: URL, name: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data().write(to: url)
        return url
    }

    func read(_ url: URL) throws -> DecodedAudio {
        guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
        return DecodedAudio(samples: [Float](repeating: 0, count: ModelAudio.sampleRate), matchesEchoInput: true)
    }
    func prefix(_ url: URL, maxSeconds: Double) throws -> (samples: [Float], sampleRate: Int) {
        (try read(url).samples, ModelAudio.sampleRate)
    }
}

struct FakeTranscriber: Transcribing {
    var segments: [Track: [TranscriptSegment]]
    var failing: Set<Track> = []
    var gaps: [Track: [Range<Double>]] = [:]

    func transcribeMeasured(_ tracks: [TrackAudio]) async throws(TranscriptionError) -> TranscriptionBatch {
        TranscriptionBatch(results: try await transcribe(tracks), gaps: gaps)
    }

    func transcribe(_ tracks: [TrackAudio]) async throws(TranscriptionError)
        -> [Track: Result<[TranscriptSegment], TranscriptionError>]
    {
        var out: [Track: Result<[TranscriptSegment], TranscriptionError>] = [:]
        for audio in tracks {
            out[audio.track] =
                failing.contains(audio.track) ? .failure(.trackFailed("fake")) : .success(segments[audio.track] ?? [])
        }
        return out
    }
}

struct FakeDiarizer: Diarizing {
    var results: [Track: Diarization]

    func diarize(_ tracks: [TrackAudio]) async throws(DiarizationError) -> [Track: Result<
        Diarization, DiarizationError
    >] {
        var out: [Track: Result<Diarization, DiarizationError>] = [:]
        for audio in tracks {
            out[audio.track] = results[audio.track].map { .success($0) } ?? .failure(.trackFailed("fake"))
        }
        return out
    }
}

struct FakeWriter: MinutesWriting {
    var result: Result<String, WriterError>
    let seen = PromptBox()

    func write(_ prompt: Prompt) async throws(WriterError) -> String {
        await seen.set(prompt)
        return try result.get()
    }
}

actor PromptBox {
    private(set) var prompt: Prompt?
    func set(_ prompt: Prompt) { self.prompt = prompt }
}

// MARK: - 試験

@Suite struct JobRunnerTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "minutes-pipeline-\(UUID().uuidString)")
    private let start = Date(timeIntervalSince1970: 1_796_895_000)  // 2026-12-10 09:30 UTC

    private func dependencies(
        transcriber: FakeTranscriber,
        diarizer: FakeDiarizer,
        writer: FakeWriter
    ) -> PipelineDependencies {
        PipelineDependencies(
            audio: FakeAudio(),
            transcriber: transcriber, diarizer: diarizer, writer: writer,
            speakers: SpeakerStore(url: root.appendingPathComponent("data/voices.json")),
            timing: StageTimingLog(url: root.appendingPathComponent("data/processing_times.jsonl")),
            output: OutputFolder(root: root.appendingPathComponent("out")),
            gate: HeavyWorkGate(), template: "Date={会議日} Lang={言語}",
            timeZone: TimeZone(identifier: "UTC")!, now: { Date(timeIntervalSince1970: 1_796_900_000) })
    }

    private func line(_ start: Double, _ end: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(start: start, end: end, text: text)
    }

    @Test(arguments: [true, false])
    func echoUsesOriginalChannelOnlyWhenNeeded(native: Bool) throws {
        struct Input: AudioLoading {
            var native: Bool
            func read(_ url: URL) throws -> DecodedAudio {
                let samples = (0..<160_000).map { Float(($0 / 160) % 13) / 32 }
                return DecodedAudio(samples: samples, matchesEchoInput: native)
            }
            func prefix(_ url: URL, maxSeconds: Double) throws -> (samples: [Float], sampleRate: Int) {
                if native { Issue.record("同じ音声を再度読み込みました") }
                #expect(maxSeconds == 600)
                return ([Float](repeating: 0, count: 160_000), 16_000)
            }
        }
        var deps = dependencies(
            transcriber: FakeTranscriber(segments: [:]), diarizer: FakeDiarizer(results: [:]),
            writer: FakeWriter(result: .success("test")))
        deps.audio = Input(native: native)
        let runner = JobRunner(dependencies: deps)
        let loaded = try runner.loadAudio(.dual(app: root, mic: root, micDelay: 0), includeMicrophone: true)
        #expect(runner.measureEcho(loaded).measured == native)
    }

    @Test func speakerTimingsAreSeparatedInReportAndSavedLog() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        struct MeasuredSpeaker: Diarizing {
            func diarize(_ tracks: [TrackAudio]) async throws(DiarizationError) -> [Track: Result<
                Diarization, DiarizationError
            >] {
                [.single: .success(Diarization(turns: []))]
            }
            func diarizeMeasured(_ tracks: [TrackAudio]) async throws(DiarizationError) -> DiarizationBatch {
                var timings = DiarizationBatch.Timings()
                timings.load = .milliseconds(220)
                timings.inference = .seconds(2)
                timings.embeddings = .seconds(3)
                var voice = DiarizationBatch.Voice()
                voice.load = .milliseconds(500)
                voice.prepare = .milliseconds(250)
                voice.inference = .milliseconds(2_250)
                voice.windows = [1, 4, 2, 0]
                timings.voice = voice
                return DiarizationBatch(results: try await diarize(tracks), timings: timings)
            }
        }
        var deps = dependencies(
            transcriber: FakeTranscriber(segments: [.single: [line(0, 1, "架空の発話")]]),
            diarizer: FakeDiarizer(results: [:]), writer: FakeWriter(result: .failure(.cancelled)))
        deps.diarizer = MeasuredSpeaker()
        deps.writer = nil
        let spec = JobSpec(
            title: "架空", meetingStart: nil, enqueuedAt: start,
            audio: .single(try FakeAudio.input(in: root, name: "sample.wav")))
        let report = await JobRunner(dependencies: deps).run(spec, naming: FixedNamingResolver())
        #expect(report.stages["nemotronLoad"] == 0.22)
        #expect(report.stages["nemotronInference"] == 2)
        #expect(report.stages["voiceEmbeddings"] == 3)
        #expect(report.stages["voiceLoad"] == 0.5)
        #expect(report.stages["voicePrepare"] == 0.25)
        #expect(report.stages["voiceInference"] == 2.25)
        #expect(report.stages["voiceFirstInference"] == nil)
        #expect((0...3).map { report.stages["voiceWindowCount\($0)"] } == [1, 4, 2, 0])
        let contents = try String(
            contentsOf: root.appendingPathComponent("data/processing_times.jsonl"), encoding: .utf8)
        let entries = try contents.split(separator: "\n").map {
            try JSONDecoder().decode(StageTimingLog.Entry.self, from: Data($0.utf8))
        }
        #expect(entries.first?.detailSeconds?["nemotronLoad"] == nil)
        #expect(entries.last?.detailSeconds?["nemotronLoad"] == 0.22)
        // 比較用の細かい内訳は、常用の記録には足さない。
        #expect(entries.last?.detailSeconds?["voicePrepare"] == nil)
        #expect(entries.last?.detailSeconds?["voiceWindowCount1"] == nil)
        #expect(!contents.contains("架空"))
    }

    @Test(arguments: ["normal", "pressure", "recording", "ineffective", "missing"])
    func overlapGuardsAndMicrophoneFallback(scenario: String) async throws {
        struct Canceller: EchoCancelling {
            let scenario: String
            func cancel(mic: [Float], reference: [Float], referenceLead: Double) throws
                -> (samples: [Float], windows: [EchoReduction])
            {
                #expect(referenceLead == 0.2)
                if scenario == "missing" { throw EchoFailure.missingModel }
                let windows = (0..<20).map { i in
                    EchoReduction(
                        remoteLevel: i < 10 ? -20 : -80,
                        decibels: i < 10 && scenario != "ineffective" ? 8 : 0)
                }
                return ([0.25], windows)
            }
        }
        struct Engine: MicrophonePreparingTranscriber {
            let overlap: Bool
            let expected: [Float]
            func transcribeMeasured(_ tracks: [TrackAudio], hints: [String]) async throws(TranscriptionError)
                -> TranscriptionBatch
            {
                #expect(hints == ["VQJ"])
                return TranscriptionBatch(results: try await transcribe(tracks))
            }
            func transcribe(_ tracks: [TrackAudio]) async throws(TranscriptionError)
                -> [Track: Result<[TranscriptSegment], TranscriptionError>]
            {
                #expect(!overlap)
                #expect(tracks.last?.samples == expected)
                return [.local: .success([]), .remote: .success([])]
            }
            func transcribe(remote: TrackAudio, hints: [String], prepare: @escaping MicrophonePreparation)
                async throws(TranscriptionError) -> (TranscriptionBatch, PreparedMicrophone)
            {
                #expect(overlap)
                #expect(hints == ["VQJ"])
                #expect(remote.track == .remote)
                let mic: PreparedMicrophone
                do { mic = try await prepare() } catch { throw .cancelled }
                #expect(mic.audio.samples == expected)
                return (TranscriptionBatch(results: [.remote: .success([]), .local: .success([])]), mic)
            }
        }
        var deps = dependencies(
            transcriber: FakeTranscriber(segments: [:]),
            diarizer: FakeDiarizer(results: [:]), writer: FakeWriter(result: .success("")))
        deps.underMemoryPressure = { scenario == "pressure" }
        deps.isRecording = { scenario == "recording" }
        let overlap = scenario != "pressure" && scenario != "recording"
        let corrected = scenario != "ineffective" && scenario != "missing"
        let expected: [Float] = corrected ? [0.25] : [0.75]
        deps.echoCanceller = Canceller(scenario: scenario)
        deps.transcriber = Engine(overlap: overlap, expected: expected)
        defer { try? FileManager.default.removeItem(at: root) }
        let glossary = GlossaryStore(url: root.appendingPathComponent("data/glossary.json"))
        try await glossary.save([GlossaryEntry(term: "VQJ")])
        deps.glossary = glossary
        var echo = EchoReport.notMeasured
        echo.affected = true
        var warnings: [String] = []
        var stages: [String: Double] = [:]
        var peak: UInt64?
        let (_, tracks, _) = try await JobRunner(dependencies: deps).transcribe(
            [.init(track: .remote, samples: [1]), .init(track: .local, samples: [0.75])],
            delay: 0.2, echo: &echo, warnings: &warnings, stages: &stages, workerPeak: &peak)
        #expect(echo.removed == corrected)
        #expect(warnings.isEmpty == corrected)
        #expect(tracks.last?.samples == expected)
        #expect((stages["echoOverlap"] != nil) == overlap)
        #expect(stages["echoCancelling"] != nil)
    }

    @Test func benchmarkSeparatesInferenceFromRetryAndSkipsGeneration() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        struct Measured: Transcribing {
            func transcribe(_ tracks: [TrackAudio]) async throws(TranscriptionError)
                -> [Track: Result<[TranscriptSegment], TranscriptionError>]
            { throw .cancelled }
            func transcribeMeasured(_ tracks: [TrackAudio]) async throws(TranscriptionError)
                -> TranscriptionBatch
            {
                var times = TranscriptionBatch.Timings()
                times.workerPeakBytes = 123456
                times.load = .seconds(2)
                times.inference = .seconds(5)
                times.postprocessing = .milliseconds(40)
                return TranscriptionBatch(
                    results: [.single: .success([.init(start: 0, end: 1, text: "本文")])], timings: times)
            }
        }
        var deps = dependencies(
            transcriber: FakeTranscriber(segments: [:]),
            diarizer: FakeDiarizer(results: [.single: Diarization(turns: [])]),
            writer: FakeWriter(result: .failure(.cancelled)))
        deps.transcriber = Measured()
        deps.writer = nil
        let spec = JobSpec(
            title: "架空", meetingStart: nil, enqueuedAt: start,
            audio: .single(try FakeAudio.input(in: root, name: "sample.wav")))
        let report = await JobRunner(dependencies: deps).run(spec, naming: FixedNamingResolver())
        #expect(report.state == "done")
        #expect(report.transcriptPath != nil)
        #expect(report.protocolPath == nil)
        #expect(report.warnings.isEmpty)
        #expect(report.stages["generatingMinutes"] == nil)
        #expect(report.stages["asrWait"] != nil)
        #expect(report.workerPeakBytes == 123456)
        let log = StageTimingLog.read(root.appendingPathComponent("data/processing_times.jsonl"))
        #expect(log.first?.workerPeakBytes == 123456)
        #expect(report.stages["asrLoad"] == 2)
        #expect(report.stages["asrInference"] == 5)
        #expect(report.stages["asrPostprocess"] == 0.04)
    }

    @Test func dualTrackJobWritesLabeledTranscriptAndMinutes() async throws {
        let app = try FakeAudio.input(in: root, name: "x_相手側.wav")
        let mic = try FakeAudio.input(in: root, name: "x_マイク.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = FakeWriter(result: .success("\n# 議事録\n"))
        let runner = JobRunner(
            dependencies: dependencies(
                transcriber: FakeTranscriber(segments: [
                    .remote: [line(0, 1, "相手です。")], .local: [line(0, 1, "自分です。")],
                ]),
                diarizer: FakeDiarizer(results: [
                    .remote: Diarization(
                        turns: [.init(start: 0, end: 1, speaker: "話者1")], speakingTimes: ["話者1": 1],
                        embeddings: ["話者1": [1, 0]]),
                    .local: Diarization(turns: [.init(start: 0, end: 1, speaker: "話者1")]),
                ]),
                writer: writer))
        let spec = JobSpec(
            title: "定例", meetingStart: start, enqueuedAt: start, audio: .dual(app: app, mic: mic, micDelay: 2))
        let report = await runner.run(
            spec, naming: FixedNamingResolver(overrides: ["相手側の話者1": "田中"], confirmed: true))

        #expect(report.state == "done")
        #expect(report.warnings.isEmpty)
        #expect(report.name.hasPrefix("20261210_0930_定例_"))
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        // マイク側は micDelay（2 秒）だけ後ろ。マイク側の話者には声が無いので、前置きの無いラベルのまま。
        #expect(transcript == "[00:00] 田中: 相手です。\n[00:02] 話者1: 自分です。")
        let minutes = try String(contentsOfFile: try #require(report.protocolPath), encoding: .utf8)
        #expect(minutes == "\n# 議事録\n\n\n---\n\n## 文字起こし全文\n\n" + transcript)
        #expect(await writer.seen.prompt?.system.hasSuffix("Date=2026-12-10 Lang=Japanese") == true)
        // 確かめた名前だけ、声を覚える。
        let stored = try await SpeakerStore(url: root.appendingPathComponent("data/voices.json")).load()
        #expect(stored.map(\.name) == ["田中"])
        let timing = try String(contentsOf: root.appendingPathComponent("data/processing_times.jsonl"), encoding: .utf8)
        #expect(timing.split(separator: "\n").count == 3)
        #expect(!timing.contains("定例"))
    }

    /// 回り込んだ相手の声は、文字起こしに残さず、話者分離にも渡さない。同じ頃に話した自分の発言は残す。
    @Test func echoedLinesLeaveNoExtraSpeaker() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        struct Loud: AudioLoading {
            func read(_ url: URL) throws -> DecodedAudio {
                DecodedAudio(
                    samples: [Float](repeating: 0.1, count: 6 * ModelAudio.sampleRate), matchesEchoInput: true)
            }
            func prefix(_ url: URL, maxSeconds: Double) throws -> (samples: [Float], sampleRate: Int) {
                (try read(url).samples, ModelAudio.sampleRate)
            }
        }
        struct Diarizer: Diarizing {
            func diarize(_ tracks: [TrackAudio]) async throws(DiarizationError) -> [Track: Result<
                Diarization, DiarizationError
            >] {
                let rate = ModelAudio.sampleRate
                let mic = tracks.first { $0.track == .local }?.samples ?? []
                #expect(mic[..<rate].allSatisfy { $0 == 0.1 })
                #expect(mic[rate..<(2 * rate)].allSatisfy { $0 == 0 })
                #expect(mic[(2 * rate)...].allSatisfy { $0 == 0.1 })
                return [
                    .remote: .success(Diarization(turns: [.init(start: 0, end: 6, speaker: "話者1")])),
                    .local: .success(Diarization(turns: [.init(start: 3, end: 5, speaker: "話者1")])),
                ]
            }
        }
        var deps = dependencies(
            transcriber: FakeTranscriber(segments: [
                .remote: [line(1, 2, "お疲れ様です。"), line(3, 5, "資料を送りました。")],
                .local: [line(1, 2, "お疲れ様です"), line(3.2, 4.8, "確認します。")],
            ]),
            diarizer: FakeDiarizer(results: [:]), writer: FakeWriter(result: .failure(.cancelled)))
        deps.audio = Loud()
        deps.diarizer = Diarizer()
        deps.writer = nil
        let spec = JobSpec(
            title: "架空", meetingStart: nil, enqueuedAt: start, audio: .dual(app: root, mic: root, micDelay: 0))
        let report = await JobRunner(dependencies: deps).run(spec, naming: FixedNamingResolver())
        #expect(report.state == "done")
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(transcript.components(separatedBy: "お疲れ様です").count == 2)
        #expect(transcript.contains("確認します。"))
    }

    @Test func importWithoutDateUsesUnknownAndKeepsInputsInPlace() async throws {
        let audio = try FakeAudio.input(in: root, name: "01_poc_kickoff.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = FakeWriter(result: .success("# 議事録"))
        let runner = JobRunner(
            dependencies: dependencies(
                transcriber: FakeTranscriber(segments: [.single: [line(0, 1, "一"), line(1.5, 2, "二")]]),
                diarizer: FakeDiarizer(results: [
                    .single: Diarization(turns: [.init(start: 0, end: 3, speaker: "話者1")])
                ]),
                writer: writer))
        let spec = JobSpec(title: "01_poc_kickoff", meetingStart: nil, enqueuedAt: start, audio: .single(audio))
        let report = await runner.run(spec, naming: FixedNamingResolver())
        #expect(report.state == "done")
        #expect(await writer.seen.prompt?.system == "Date=不明 Lang=Japanese")
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(transcript == "[00:00] 話者1: 一二")
        #expect(FileManager.default.fileExists(atPath: audio.path))
        // 声が無いので名前付けも記憶も無い。
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("data/voices.json").path))
    }

    @Test func minutesFailureKeepsTranscriptWithWarning() async throws {
        let audio = try FakeAudio.input(in: root, name: "a.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = JobRunner(
            dependencies: dependencies(
                transcriber: FakeTranscriber(segments: [.single: [line(0, 1, "一")]]),
                diarizer: FakeDiarizer(results: [:]),
                writer: FakeWriter(result: .failure(.truncated))))
        let report = await runner.run(
            JobSpec(title: "a", meetingStart: nil, enqueuedAt: start, audio: .single(audio)),
            naming: FixedNamingResolver())
        #expect(report.state == "done")
        #expect(report.protocolPath == nil)
        #expect(report.warnings.contains(JobRunner.minutesFailedWarning))
        #expect(report.warnings.contains("Speaker diarization failed"))
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(transcript == "[00:00] 一")
    }

    /// 発言の無い録音から、架空の議事録を作らない。文字起こしのファイルは残し、失敗とは区別する。
    @Test(arguments: [[String](), ["  "]])
    func recordingWithoutSpeechHasNoMinutes(texts: [String]) async throws {
        let audio = try FakeAudio.input(in: root, name: "a.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = FakeWriter(result: .success("# 議事録 - 架空の会議"))
        let runner = JobRunner(
            dependencies: dependencies(
                transcriber: FakeTranscriber(segments: [.single: texts.map { line(0, 1, $0) }]),
                diarizer: FakeDiarizer(results: [:]), writer: writer))
        let report = await runner.run(
            JobSpec(title: "a", meetingStart: nil, enqueuedAt: start, audio: .single(audio)),
            naming: FixedNamingResolver())
        #expect(report.state == "done")
        #expect(report.transcriptPath != nil)
        #expect(report.protocolPath == nil)
        #expect(!report.warnings.contains(JobRunner.minutesFailedWarning))
        #expect(await writer.seen.prompt == nil)
    }

    @Test func oneTrackFailingContinuesWithTheOther() async throws {
        let app = try FakeAudio.input(in: root, name: "y_相手側.wav")
        let mic = try FakeAudio.input(in: root, name: "y_マイク.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = JobRunner(
            dependencies: dependencies(
                transcriber: FakeTranscriber(
                    segments: [.remote: [line(0, 1, "相手")]], failing: [.local]),
                diarizer: FakeDiarizer(results: [
                    .remote: Diarization(turns: [.init(start: 0, end: 1, speaker: "話者2")])
                ]),
                writer: FakeWriter(result: .success("ok"))))
        let report = await runner.run(
            JobSpec(title: "y", meetingStart: nil, enqueuedAt: start, audio: .dual(app: app, mic: mic, micDelay: 0)),
            naming: FixedNamingResolver())
        #expect(report.state == "done")
        #expect(report.warnings.contains("Transcription of the mic track failed"))
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(
            transcript == "※ 文字起こしの注記: マイクの音声を文字起こしできませんでした。この側の発言は入っていません。\n\n[00:00] 話者2: 相手")
    }

    /// 一部だけ認識できなかった音声は、残りの発言を使い、欠けた時刻を注記に残す。保存した分析から仕上げても同じ。
    @Test func skippedPartsAreNotedInTheTranscript() async throws {
        let app = try FakeAudio.input(in: root, name: "z_相手側.wav")
        let mic = try FakeAudio.input(in: root, name: "z_マイク.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        var deps = dependencies(
            transcriber: FakeTranscriber(
                segments: [.remote: [line(0, 1, "相手")], .local: [line(100, 101, "自分です")]],
                gaps: [.remote: [30..<60, 3600..<3630], .local: [10..<40]]),
            diarizer: FakeDiarizer(results: [:]), writer: FakeWriter(result: .success("ok")))
        deps.diarizer = FakeDiarizer(results: [.remote: Diarization(turns: []), .local: Diarization(turns: [])])
        let runner = JobRunner(dependencies: deps)
        let spec = JobSpec(
            title: "z", meetingStart: nil, enqueuedAt: start, audio: .dual(app: app, mic: mic, micDelay: 2))
        let analyzed = try await runner.analyze(spec).get()
        #expect(analyzed.segments.map(\.text) == ["相手", "自分です"])
        let restored = try JSONDecoder().decode(AnalyzedJob.self, from: JSONEncoder().encode(analyzed))
        let report = await runner.finish(restored, decision: nil)
        #expect(report.state == "done")
        #expect(report.warnings.contains("Part of the app track could not be transcribed"))
        #expect(report.warnings.contains("Part of the mic track could not be transcribed"))
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        // マイク側の時刻は、行と同じく録音のずれ（2秒）を足す。
        #expect(
            transcript.hasPrefix(
                "※ 文字起こしの注記: 相手側の音声のうち、00:30〜01:00、1:00:00〜1:00:30 を文字起こしできませんでした。\n"
                    + "※ 文字起こしの注記: マイクの音声のうち、00:12〜00:42 を文字起こしできませんでした。\n\n[00:00] "))
    }

    @Test func transcriptionFailureFailsTheJob() async throws {
        let audio = try FakeAudio.input(in: root, name: "b.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = JobRunner(
            dependencies: dependencies(
                transcriber: FakeTranscriber(segments: [:], failing: [.single]),
                diarizer: FakeDiarizer(results: [:]),
                writer: FakeWriter(result: .success("ok"))))
        let report = await runner.run(
            JobSpec(title: "b", meetingStart: nil, enqueuedAt: start, audio: .single(audio)),
            naming: FixedNamingResolver())
        #expect(report.state == "error")
    }

    @Test func gateRunsHeavyWorkOneAtATime() async throws {
        let gate = HeavyWorkGate()
        let counter = Counter()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await gate.withPermit(.transcriptionModel) { () async throws -> Void in
                        await counter.enter()
                        try await Task.sleep(for: .milliseconds(20))
                        await counter.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await counter.maximum == 1)
    }
    @Test func cancelledWaiterNeverRunsAndDoesNotBlockTheNextOne() async throws {
        let gate = HeavyWorkGate()
        let (stream, release) = AsyncStream.makeStream(of: Void.self)
        let holder = Task {
            try await gate.withPermit(.transcriptionModel) {
                for await _ in stream { break }
            }
        }
        defer { release.finish() }
        while await gate.current == nil { await Task.yield() }
        let waiting = Task {
            try await gate.withPermit(.minutesGeneration) { () async throws -> Void in Issue.record("取り消した処理が実行されました") }
        }
        while await gate.waitingCount == 0 { await Task.yield() }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(await gate.waitingCount == 0)
        release.finish()
        try await holder.value
        let value = try await gate.withPermit(.minutesGeneration) { 42 }
        #expect(value == 42)
    }

    /// 条件が満たされるまで待つ（最大 10 秒）。
    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<1_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("待ちきれなかった")
    }

    @Test func thrownDiarizationCancelDoesNotWriteMinutes() async throws {
        let audio = try FakeAudio.input(in: root, name: "cancel-throw.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        struct ThrowingCancel: Diarizing {
            func diarize(_ tracks: [TrackAudio]) async throws(DiarizationError) -> [Track: Result<
                Diarization, DiarizationError
            >] {
                throw .cancelled
            }
        }
        let writer = FakeWriter(result: .success("# 議事録"))
        var deps = dependencies(
            transcriber: FakeTranscriber(segments: [.single: [line(0, 1, "一")]]),
            diarizer: FakeDiarizer(results: [:]), writer: writer)
        deps.diarizer = ThrowingCancel()
        let report = await JobRunner(dependencies: deps).run(
            JobSpec(title: "cancel-throw", meetingStart: nil, enqueuedAt: start, audio: .single(audio)),
            naming: FixedNamingResolver())
        #expect(report.state == "error")
        #expect(report.protocolPath == nil)
        #expect(await writer.seen.prompt == nil)
        #expect(!report.warnings.contains("Speaker diarization failed"))
    }

    @Test func cancellationErrorDuringDiarizationDoesNotWriteMinutes() async throws {
        let audio = try FakeAudio.input(in: root, name: "cancel-error.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = HeavyWorkGate()
        let occupied = Gate()
        let hold = Gate()
        let writer = FakeWriter(result: .success("# 議事録"))
        var deps = dependencies(
            transcriber: FakeTranscriber(segments: [.single: [line(0, 1, "一")]]),
            diarizer: FakeDiarizer(results: [.single: Diarization(turns: [])]), writer: writer)
        deps.gate = gate
        let runner = JobRunner(dependencies: deps)
        let spec = JobSpec(title: "cancel-error", meetingStart: nil, enqueuedAt: start, audio: .single(audio))
        let holder = TaskBox()
        let analyzing = Task {
            await runner.analyze(spec) { stage in
                guard stage == .diarizing else { return }
                // 文字起こしのあと、話者分離が排他を待つ前に門を塞ぐ。
                await holder.start {
                    try await gate.withPermit(.minutesGeneration) {
                        await occupied.open()
                        await hold.wait()
                    }
                }
                await occupied.wait()
            }
        }
        try await waitUntil { await gate.waitingCount == 1 }
        analyzing.cancel()
        let result = await analyzing.value
        await hold.open()
        try await holder.value()
        #expect(result == .failure(.cancelled))
        #expect(await writer.seen.prompt == nil)
    }

    @Test func trackCancelDoesNotWriteMinutes() async throws {
        let app = try FakeAudio.input(in: root, name: "cancel-track_相手側.wav")
        let mic = try FakeAudio.input(in: root, name: "cancel-track_マイク.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        struct TrackCancel: Diarizing {
            func diarize(_ tracks: [TrackAudio]) async throws(DiarizationError) -> [Track: Result<
                Diarization, DiarizationError
            >] {
                [
                    .remote: .success(Diarization(turns: [.init(start: 0, end: 1, speaker: "話者1")])),
                    .local: .failure(.cancelled),
                ]
            }
        }
        let writer = FakeWriter(result: .success("# 議事録"))
        var deps = dependencies(
            transcriber: FakeTranscriber(segments: [
                .remote: [line(0, 1, "相手")], .local: [line(0, 1, "自分")],
            ]),
            diarizer: FakeDiarizer(results: [:]), writer: writer)
        deps.diarizer = TrackCancel()
        let report = await JobRunner(dependencies: deps).run(
            JobSpec(
                title: "cancel-track", meetingStart: nil, enqueuedAt: start,
                audio: .dual(app: app, mic: mic, micDelay: 0)),
            naming: FixedNamingResolver())
        #expect(report.state == "error")
        #expect(report.protocolPath == nil)
        #expect(await writer.seen.prompt == nil)
        #expect(!report.warnings.contains("Speaker diarization failed"))
    }

    @Test func ordinaryDiarizationFailureStillWritesMinutes() async throws {
        let audio = try FakeAudio.input(in: root, name: "diarize-fail.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        struct FailingDiarizer: Diarizing {
            func diarize(_ tracks: [TrackAudio]) async throws(DiarizationError) -> [Track: Result<
                Diarization, DiarizationError
            >] {
                throw .modelLoadFailed("fake")
            }
        }
        let writer = FakeWriter(result: .success("# 議事録"))
        var deps = dependencies(
            transcriber: FakeTranscriber(segments: [.single: [line(0, 1, "一")]]),
            diarizer: FakeDiarizer(results: [:]), writer: writer)
        deps.diarizer = FailingDiarizer()
        deps.writer = writer
        let report = await JobRunner(dependencies: deps).run(
            JobSpec(title: "diarize-fail", meetingStart: nil, enqueuedAt: start, audio: .single(audio)),
            naming: FixedNamingResolver())
        #expect(report.state == "done")
        #expect(report.protocolPath != nil)
        #expect(report.warnings.contains("Speaker diarization failed"))
        #expect(await writer.seen.prompt != nil)
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(transcript == "[00:00] 一")
    }

}

/// 試験の途中で始める門の保持。
actor TaskBox {
    private var task: Task<Void, any Error>?

    func start(_ body: @escaping @Sendable () async throws -> Void) {
        task = Task { try await body() }
    }

    func value() async throws {
        try await task?.value
    }
}

actor Counter {
    private var current = 0
    private(set) var maximum = 0
    func enter() {
        current += 1
        maximum = max(maximum, current)
    }
    func leave() { current -= 1 }
}

@Suite struct TuningFeaturesPipelineTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "minutes-tuning-\(UUID().uuidString)")

    private func dependencies(
        options: JobOptions, glossary: GlossaryStore?,
        writer: any MinutesWriting = FakeWriter(result: .success("# 議事録"))
    ) -> PipelineDependencies {
        PipelineDependencies(
            audio: FakeAudio(),
            transcriber: FakeTranscriber(segments: [
                .remote: [TranscriptSegment(start: 0, end: 1, text: "クロードの話")],
                .local: [TranscriptSegment(start: 0.2, end: 0.8, text: "まわりの声")],
            ]),
            diarizer: FakeDiarizer(results: [
                .remote: Diarization(
                    turns: [.init(start: 0, end: 1, speaker: "話者1")], speakingTimes: ["話者1": 1],
                    embeddings: ["話者1": [1, 0]]),
                .local: Diarization(
                    turns: [.init(start: 0, end: 1, speaker: "話者1")], speakingTimes: ["話者1": 1],
                    embeddings: ["話者1": [0, 1]]),
            ]),
            writer: writer,
            speakers: SpeakerStore(url: root.appendingPathComponent("data/voices.json")),
            timing: StageTimingLog(url: root.appendingPathComponent("data/processing_times.jsonl")),
            output: OutputFolder(root: root.appendingPathComponent("out")),
            gate: HeavyWorkGate(), template: "T", glossary: glossary, jobOptions: { options })
    }

    /// 判定には「直す」と答え、議事録の依頼文を覚える。
    private struct AgreeingWriter: MinutesWriting {
        let seen = PromptBox()
        func write(_ prompt: Prompt) async throws(WriterError) -> String {
            await seen.set(prompt)
            return "1: B"
        }
    }

    /// 用語集は議事録の依頼文にだけ効き、文字起こしのファイルは原文のまま。読めない用語集は、警告だけで先へ進む。
    @Test(arguments: [true, false])
    func excludedMicSpeakerAndGlossary(readable: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("data/glossary.json")
        let glossary = GlossaryStore(url: file)
        try await glossary.save([GlossaryEntry(term: "Claude", note: "クロード。AI")])
        if !readable { try Data("壊れた内容".utf8).write(to: file) }
        let writer = AgreeingWriter()
        let spec = JobSpec(
            title: "t", meetingStart: nil, enqueuedAt: Date(),
            audio: .dual(
                app: try FakeAudio.input(in: root, name: "t_相手側.wav"),
                mic: try FakeAudio.input(in: root, name: "t_マイク.wav"), micDelay: 0))
        let report = await JobRunner(
            dependencies: dependencies(options: JobOptions(), glossary: glossary, writer: writer)
        ).run(
            spec,
            naming: FixedNamingResolver(overrides: ["相手側の話者1": "宮崎"], confirmed: true, excluded: ["マイク側の話者1"]))
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(transcript == "[00:00] 宮崎: クロードの話")
        #expect(await writer.seen.prompt?.user == "[00:00] 宮崎: \(readable ? "Claude" : "クロード")の話")
        #expect(report.warnings.contains("The glossary could not be read") == !readable)
        #expect((report.stages["glossarySearch"] != nil) == readable)
        // 外した話者の声は覚えない。
        let stored = try await SpeakerStore(url: root.appendingPathComponent("data/voices.json")).load()
        #expect(stored.map(\.name) == ["宮崎"])
    }

    private struct HintRecorder: Transcribing {
        actor Box {
            private(set) var hints: [String]?
            func set(_ hints: [String]) { self.hints = hints }
        }
        let seen = Box()
        func transcribe(_ tracks: [TrackAudio]) async throws(TranscriptionError)
            -> [Track: Result<[TranscriptSegment], TranscriptionError>]
        {
            Dictionary(
                uniqueKeysWithValues: tracks.map {
                    ($0.track, .success([TranscriptSegment(start: 0, end: 1, text: "本文")]))
                })
        }
        func transcribeMeasured(_ tracks: [TrackAudio], hints: [String]) async throws(TranscriptionError)
            -> TranscriptionBatch
        {
            await seen.set(hints)
            return TranscriptionBatch(results: try await transcribe(tracks))
        }
    }

    /// 用語集の正式な書き方を文字起こしに渡す。用語集が無くても読めなくても、分析は警告を増やさずに進む。
    @Test(arguments: ["present", "absent", "unreadable", "none"])
    func glossaryTermsReachTheTranscriber(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("data/glossary.json")
        let glossary = GlossaryStore(url: file)
        if scenario == "present" || scenario == "unreadable" {
            try await glossary.save([GlossaryEntry(term: "VQJ", note: "部門"), GlossaryEntry(term: "備品選考会")])
        }
        if scenario == "unreadable" { try Data("壊れた内容".utf8).write(to: file) }
        let transcriber = HintRecorder()
        var deps = dependencies(options: JobOptions(), glossary: scenario == "none" ? nil : glossary)
        deps.transcriber = transcriber
        let spec = JobSpec(
            title: "t", meetingStart: nil, enqueuedAt: Date(),
            audio: .dual(
                app: try FakeAudio.input(in: root, name: "t_相手側.wav"),
                mic: try FakeAudio.input(in: root, name: "t_マイク.wav"), micDelay: 0))
        let job = try await JobRunner(dependencies: deps).analyze(spec).get()
        #expect(await transcriber.seen.hints == (scenario == "present" ? ["VQJ", "備品選考会"] : []))
        #expect(!job.warnings.contains("The glossary could not be read"))
    }

    @Test(arguments: [true, false])
    func recoverMissingSideAndKeepCaptureWarning(micMissing: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = RecordingFiles(directory: root, name: "partial")
        _ = try FakeAudio.input(in: root, name: (micMissing ? files.app : files.mic).lastPathComponent)
        var spec = JobSpec(
            title: "t", meetingStart: nil, enqueuedAt: Date(),
            audio: .dual(app: files.app, mic: files.mic, micDelay: 0), recordings: files)
        spec.recordingWarnings = ["warning"]
        let deps = dependencies(options: JobOptions(), glossary: nil)
        let runner = JobRunner(dependencies: deps)
        #expect(throws: (any Error).self) { try runner.loadAudio(spec.audio, includeMicrophone: true) }
        if !micMissing {
            let excluded = try runner.loadAudio(spec.audio, includeMicrophone: false, allowMissingTrack: true)
            #expect(excluded.tracks.isEmpty)
        }
        let restored = try JSONDecoder().decode(JobSpec.self, from: JSONEncoder().encode(spec))
        let report = await runner.run(restored, naming: FixedNamingResolver())
        #expect(report.viability == (micMissing ? .otherSideOnly : .microphoneOnly))
        #expect(report.warnings.contains("warning"))
        let text = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(text.contains("クロードの話") == micMissing)
        #expect(text.contains("まわりの声") != micMissing)
    }

    /// アプリの録音は、生成モデルが付けた会議名で、議事録・文字起こし・録音の名前をそろえる。
    /// 付けた名前が一般的なときと、コマンド版の取り込みでは、もとの名前のまま。付け直せないときも結果を失わない。
    @Test(arguments: ["named", "general", "imported", "blocked"])
    func generatedTitleNamesEveryFile(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let id = UUID()
        let old = OutputNaming.basename(title: "会議", start: start, id: id)
        let new = OutputNaming.basename(title: "販促物の納期確認", start: start, id: id)
        let files = RecordingFiles(directory: root.appendingPathComponent("staging"), name: old)
        for url in files.all {
            _ = try FakeAudio.input(in: root.appendingPathComponent("staging"), name: url.lastPathComponent)
        }
        try RecordingMetadata(
            title: "会議", appName: "架空アプリ", startedAt: start, stoppedAt: start, micDelaySeconds: 1, files: files
        ).write(to: files.meta)
        let heading = scenario == "general" ? "会議" : "販促物の納期確認"
        var deps = dependencies(
            options: JobOptions(), glossary: nil, writer: FakeWriter(result: .success("# 議事録 - \(heading)\n本文")))
        deps.timeZone = .autoupdatingCurrent
        if scenario == "blocked" {
            _ = try FakeAudio.input(in: deps.output.recordingsDirectory, name: new + "_ミックス.wav")
        }
        let spec = JobSpec(
            id: id, title: "会議", meetingStart: start, enqueuedAt: start,
            audio: .dual(app: files.app, mic: files.mic, micDelay: 0),
            recordings: scenario == "imported" ? nil : files)
        let report = await JobRunner(dependencies: deps).run(spec, naming: FixedNamingResolver())

        let name = scenario == "named" ? new : old
        #expect(report.name == name)
        #expect(report.protocolPath == deps.output.minutesURL(name).path)
        #expect(report.transcriptPath == deps.output.transcriptURL(name).path)
        let texts = try FileManager.default.contentsOfDirectory(atPath: deps.output.minutesDirectory.path)
        #expect(Set(texts) == [name + ".md", name + ".txt"])
        guard scenario != "imported" else {
            #expect(files.all.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            return
        }
        let moved = RecordingFiles(directory: deps.output.recordingsDirectory, name: name)
        #expect(moved.all.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        let metadata = try #require(RecordingMetadata(contentsOf: moved.meta))
        #expect(metadata.title == (scenario == "named" ? "販促物の納期確認" : "会議"))
        #expect(metadata.files == moved.all.map(\.lastPathComponent))
        #expect(metadata.micDelaySeconds == 1)
    }

    @Test(arguments: [true, false])
    func legacyRemoteCollisionDoesNotGenerateMinutesFromAnAmbiguousTranscript(legacy: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = FakeWriter(result: .success("# 議事録"))
        var deps = dependencies(options: JobOptions(), glossary: nil, writer: writer)
        deps.micLabel = "Remote"
        let runner = JobRunner(dependencies: deps)
        let spec = JobSpec(
            title: "t", meetingStart: nil, enqueuedAt: Date(),
            audio: .dual(
                app: try FakeAudio.input(in: root, name: "app.wav"),
                mic: try FakeAudio.input(in: root, name: "mic.wav"), micDelay: 0))
        var job = try await runner.analyze(spec).get()
        if legacy { for i in job.segments.indices { job.segments[i].track = nil } }
        let report = await runner.finish(
            job,
            decision: NamingDecision(
                names: [:], confirmedByUser: true, excluded: ["マイク側の話者1"]))
        let text = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(!text.contains("まわりの声"))
        #expect(text.contains("クロードの話") != legacy)
        #expect(text.contains("元の録音") == legacy)
        #expect(report.warnings.isEmpty != legacy)
        #expect((await writer.seen.prompt == nil) == legacy)
    }

    @Test func echoExcludesUnprefixedMicrophoneWhenRemoteDiarizationFails() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let deps = dependencies(options: JobOptions(), glossary: nil)
        let runner = JobRunner(dependencies: deps)
        let spec = JobSpec(
            title: "t", meetingStart: nil, enqueuedAt: Date(),
            audio: .dual(
                app: try FakeAudio.input(in: root, name: "app.wav"),
                mic: try FakeAudio.input(in: root, name: "mic.wav"), micDelay: 0))
        var job = try await runner.analyze(spec).get()
        job.plan = .localOnly(Diarization(turns: [], embeddings: ["話者1": [1, 0]]))
        job.echo.affected = true
        _ = await runner.finish(
            job, decision: NamingDecision(names: ["マイク側の話者1": "甲"], confirmedByUser: true))
        #expect(try await deps.speakers.load().isEmpty)
        // 保存済みの前置きなしラベルでも、エコーの影響があるマイク側は覚えない。
        _ = await runner.finish(job, decision: NamingDecision(names: ["話者1": "甲"], confirmedByUser: true))
        #expect(try await deps.speakers.load().isEmpty)
    }

    @Test func microphoneOffSkipsTheMicTrack() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let spec = JobSpec(
            title: "t", meetingStart: nil, enqueuedAt: Date(),
            audio: .dual(
                app: try FakeAudio.input(in: root, name: "u_相手側.wav"),
                mic: root.appendingPathComponent("missing.wav"), micDelay: 0))
        let report = await JobRunner(
            dependencies: dependencies(options: JobOptions(includeMicrophone: false), glossary: nil)
        ).run(spec, naming: FixedNamingResolver())
        let transcript = try String(contentsOfFile: try #require(report.transcriptPath), encoding: .utf8)
        #expect(report.viability == .microphoneExcluded)
        #expect(!report.echo.measured)
        #expect(transcript == "[00:00] 相手側の話者1: クロードの話")
    }

    @Test func suggestsExcludingMicSpeakersThatAreNotMe() {
        let me = KnownVoice(name: "自分", embeddings: [[Float](repeating: 1, count: 448)])
        let legacy = KnownVoice(name: "自分", embeddings: [[Float](repeating: 1, count: 192)])
        let matches: [String: VoiceMatcher.Match] = [
            "マイク側の話者1": .init(assignedName: "自分", topCandidates: [], isMatched: true),
            "マイク側の話者2": .init(assignedName: "マイク側の話者2", topCandidates: [], isMatched: false),
            "相手側の話者1": .init(assignedName: "相手側の話者1", topCandidates: [], isMatched: false),
        ]
        let plan = LabelingPlan.bothSides(remote: Diarization(turns: []), local: Diarization(turns: []))
        #expect(
            JobRunner.suggestedExclusions(plan: plan, matches: matches, stored: [me], ownName: "自分") == ["マイク側の話者2"])
        // 自分の声が旧版のものしかない場合、マイク側を勝手に除外しない。
        #expect(JobRunner.suggestedExclusions(plan: plan, matches: matches, stored: [legacy], ownName: "自分").isEmpty)
        // 自分の声を覚えていなければ、案を出さない。
        #expect(JobRunner.suggestedExclusions(plan: plan, matches: matches, stored: [], ownName: "自分").isEmpty)
        #expect(JobRunner.suggestedExclusions(plan: plan, matches: matches, stored: [me], ownName: nil).isEmpty)
    }
}
