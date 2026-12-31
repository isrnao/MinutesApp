import Darwin
import Dispatch
import Foundation
import MinutesCore
import MinutesPipeline

/// 署名したアプリの中に固定したモデルだけを渡す。カタログ名による自動取得は使わない。
struct HaasAssets: Sendable {
    static let name = "Haas-629M-ja-v1.5-Q8_0.gguf"
    static let checksum = "33e969d6609e7f511b2bdadbbe32630ce86ec68f179c9d8ee51639d07aea294b"
    let executable: URL
    let model: URL

    static var bundled: Self {
        let helpers = ModelPack.helper.deletingLastPathComponent().resolvingSymlinksInPath()
        return Self(
            executable: helpers.appendingPathComponent("speech"),
            model: helpers.deletingLastPathComponent().appendingPathComponent("Resources").appendingPathComponent(name))
    }

    var executableReady: Bool {
        let info = try? executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return info?.isRegularFile == true && info?.isSymbolicLink == false
            && FileManager.default.isExecutableFile(atPath: executable.path)
    }

    var modelReady: Bool {
        let info = try? model.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        return info?.isRegularFile == true && info?.isSymbolicLink == false && info?.fileSize == 683_840_800
    }

    func verify() throws {
        guard executableReady, modelReady else { throw ModelPack.PackError.incomplete }
        guard try ModelPack.digest(model) == Self.checksum else { throw ModelPack.PackError.incompatible }
    }
}

/// 1会議につき1ワーカー。音声と結果は匿名パイプだけを通し、時刻は元の録音に合わせる。
struct HaasTranscriber: MicrophonePreparingTranscriber {
    let assets: HaasAssets
    let limit: Int
    /// 試験で偽のワーカーを使うときだけ外す。本番は資産を照合してから起動する。
    var checksAssets = true
    /// 試験で期限を短くするときだけ変える。
    var requestTimeout: Duration = Tuning.haasRequestTimeout
    static let rate = 16_000

    func transcribe(_ tracks: [TrackAudio]) async throws(TranscriptionError)
        -> [Track: Result<[TranscriptSegment], TranscriptionError>]
    {
        try await transcribeMeasured(tracks).results
    }

    func transcribeMeasured(_ tracks: [TrackAudio]) async throws(TranscriptionError)
        -> TranscriptionBatch
    {
        try await transcribeMeasured(tracks, hints: [])
    }

    func transcribeMeasured(_ tracks: [TrackAudio], hints: [String]) async throws(TranscriptionError)
        -> TranscriptionBatch
    {
        try await run(tracks, hints: hints, prepare: nil).0
    }

    func transcribe(remote: TrackAudio, hints: [String], prepare: @escaping MicrophonePreparation)
        async throws(TranscriptionError) -> (TranscriptionBatch, PreparedMicrophone)
    {
        let (batch, microphone) = try await run([remote], hints: hints, prepare: prepare)
        guard let microphone else { throw .trackFailed("HaasMicrophone") }
        return (batch, microphone)
    }

    private func run(_ tracks: [TrackAudio], hints: [String], prepare: MicrophonePreparation?)
        async throws(TranscriptionError) -> (TranscriptionBatch, PreparedMicrophone?)
    {
        let process = Process()
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let session = Session(
                    assets: assets, limit: limit, hints: hints, process: process, checksAssets: checksAssets,
                    requestTimeout: requestTimeout)
                return try await session.run(tracks, prepare: prepare)
            } onCancel: {
                // パイプの読み取り中でも解除できるよう、終了要求は専用キューの外から送る。
                if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw .cancelled }
            switch HaasWorker.classify(error) {
            case .cancelled: throw .cancelled
            case .track(let reason): throw .trackFailed(reason)
            case .worker(let reason): throw .modelLoadFailed(reason)
            }
        }
    }

    static func pcm(_ sample: Float) -> Int16 {
        guard sample.isFinite else { return 0 }
        return Int16(clamping: Int((max(-1, min(1, sample)) * 32768).rounded()))
    }

    /// 上限に達する場合は末尾10秒で最も静かな100msの先頭を選ぶ。末尾の短い音声も残す。
    static func windowEnd(_ samples: [Float], start: Int, limit: Int) -> Int {
        let end = start + limit * rate
        guard end < samples.count else { return samples.count }
        let frame = rate / 10
        var best = end
        var energy = Int64.max
        for i in stride(from: end - 10 * rate, to: end - frame, by: frame) {
            var sum: Int64 = 0
            for value in samples[i..<(i + frame)] {
                let x = Int64(pcm(value))
                sum += x * x
            }
            if sum < energy {
                energy = sum
                best = i
            }
        }
        return best
    }

    /// 録音を上限ごとに区切り、順に認識する。無音だけの区間は送らない。
    /// 専用キューの上で会議の最後まで続けて動くので、送信で作った一時オブジェクトを区間ごとに解放する
    /// （120分の会議のピークが31%減った）。
    static func words(
        in samples: [Float], limit: Int, recognize: (_ block: [Int16], _ offset: Int) throws -> [WordTiming]
    ) throws -> [WordTiming] {
        var words: [WordTiming] = []
        var offset = 0
        while offset < samples.count {
            try Task.checkCancellation()
            try autoreleasepool {
                let end = windowEnd(samples, start: offset, limit: limit)
                let block = samples[offset..<end].map(pcm)
                if block.contains(where: { $0.magnitude >= 33 }) {
                    words += try recognize(block, offset)
                }
                offset = end
            }
        }
        return words
    }

    /// パイプの同期読み書きを協調スレッドから分離する。ワーカーは会議ごとに1つ。
    private actor Session {
        private let queue = DispatchSerialQueue(label: "local.llm-minutes.haas", qos: .userInitiated)
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
        let assets: HaasAssets
        let limit: Int
        let hints: [String]
        let process: Process
        let checksAssets: Bool
        let requestTimeout: Duration
        var timings = TranscriptionBatch.Timings()
        var results: [Track: Result<[TranscriptSegment], TranscriptionError>] = [:]
        var gaps: [Track: [Range<Double>]] = [:]

        init(
            assets: HaasAssets, limit: Int, hints: [String], process: Process, checksAssets: Bool,
            requestTimeout: Duration
        ) {
            self.assets = assets
            self.limit = limit
            self.hints = hints
            self.process = process
            self.checksAssets = checksAssets
            self.requestTimeout = requestTimeout
        }

        func run(_ tracks: [TrackAudio], prepare: MicrophonePreparation?) async throws
            -> (TranscriptionBatch, PreparedMicrophone?)
        {
            // 起動に失敗したときも子タスクの取消・終了を待ってからモデルの排他権を返す。
            async let microphone = prepare?()
            let start = ContinuousClock.now
            if checksAssets {
                do { try assets.verify() } catch { throw TranscriptionError.modelLoadFailed("HaasAssets") }
            }
            try Task.checkCancellation()
            let worker = try HaasWorker(process: process, assets: assets, timeout: requestTimeout)
            defer { worker.stop() }
            try Task.checkCancellation()
            try worker.ready()
            timings.load = ContinuousClock.now - start
            for track in tracks { try recognize(track, worker: worker) }
            let waiting = ContinuousClock.now
            let prepared = try await microphone
            if let prepared {
                timings.microphoneWait = ContinuousClock.now - waiting
                try recognize(prepared.audio, worker: worker)
            }
            try Task.checkCancellation()
            timings.workerPeakBytes = ProcessMemory.snapshot(pid: process.processIdentifier)?.peak
            // 終了の失敗はワーカー全体の故障。途中までのトラック結果は返さない。
            try worker.finish()
            return (TranscriptionBatch(results: results, gaps: gaps, timings: timings), prepared)
        }

        private func recognize(_ track: TrackAudio, worker: HaasWorker) throws {
            let begin = ContinuousClock.now
            var skipped: [Range<Double>] = []
            var recognized = false
            var reason: String?
            do {
                let words = try HaasTranscriber.words(in: track.samples, limit: limit) { block, offset in
                    do {
                        let words = try worker.recognize(
                            block, id: "\(track.track.rawValue)-\(offset)", offset: offset, hints: hints)
                        recognized = true
                        return words
                    } catch HaasWorker.Failure.track(let code) {
                        // この区間だけ飛ばす。ワーカーが止まっていれば、次の区間には使わない。
                        guard worker.isRunning else { throw HaasWorker.Failure.worker("HaasEOF") }
                        reason = code
                        let rate = Double(HaasTranscriber.rate)
                        let range = Double(offset) / rate..<Double(offset + block.count) / rate
                        if let last = skipped.last, last.upperBound == range.lowerBound {
                            skipped[skipped.count - 1] = last.lowerBound..<range.upperBound
                        } else {
                            skipped.append(range)
                        }
                        return []
                    }
                }
                let post = ContinuousClock.now
                timings.inference += post - begin
                // 送った区間がすべて失敗したときだけ、この音声の失敗にする。
                if let reason, !recognized {
                    results[track.track] = .failure(.trackFailed(reason))
                    return
                }
                if !skipped.isEmpty { gaps[track.track] = skipped }
                let lines = SegmentBuilder.segments(
                    text: words.map(\.word).joined(), words: words, audioDuration: track.duration)
                results[track.track] = .success(lines)
                timings.postprocessing += ContinuousClock.now - post
            } catch {
                switch HaasWorker.classify(error) {
                case .cancelled:
                    throw TranscriptionError.cancelled
                case .track(let reason), .worker(let reason):
                    // 区間だけの失敗は上で飛ばしたので、ここに来るのはワーカー全体の故障。
                    throw TranscriptionError.modelLoadFailed(reason)
                }
            }
        }
    }
}
