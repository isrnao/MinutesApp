import Foundation

/// 録音のどちらの音声か。値はジョブの記録に残るので変えない。
public enum Track: String, Sendable, Hashable, Codable, CaseIterable {
    /// 相手側（会議アプリの音。プロセスタップ）。
    case remote = "app"
    /// マイク側（自分の声）。
    case local = "mic"
    /// 音声 1 本（取り込み、またはミックス）。
    case single = "mix"
}

/// モデルに渡す音声。16kHz・モノラル・Float（`ModelAudio`）。
public struct TrackAudio: Sendable {
    public let track: Track
    public let samples: [Float]

    public init(track: Track, samples: [Float]) {
        self.track = track
        self.samples = samples
    }

    public var duration: Double { Double(samples.count) / Double(ModelAudio.sampleRate) }
}

// MARK: - 文字起こし

public enum TranscriptionError: Error, Sendable, Equatable, Codable {
    /// モデルのファイルが無い。モデルの取り込み手順は README を参照。
    case modelMissing([String])
    case modelLoadFailed(String)
    /// 1 本の音声の文字起こしが失敗した。ほかの音声は続ける。
    case trackFailed(String)
    case cancelled
}

/// 文字起こし。1 件のジョブの中で、モデルを 1 回だけ読み込み、渡された音声を順に処理して、最後に外す。
public protocol Transcribing: Sendable {
    /// モデルを読み込めなければ失敗。読み込めたら、音声ごとの結果を返す（1 本の失敗はほかを止めない）。
    func transcribe(_ tracks: [TrackAudio]) async throws(TranscriptionError)
        -> [Track: Result<[TranscriptSegment], TranscriptionError>]

    /// 内訳を取得できない実装では、結果だけを返す。
    func transcribeMeasured(_ tracks: [TrackAudio]) async throws(TranscriptionError)
        -> TranscriptionBatch

    /// 語彙のヒント（用語集の正式な書き方）を添える。ヒントを使えない実装では、無視して文字起こしする。
    func transcribeMeasured(_ tracks: [TrackAudio], hints: [String]) async throws(TranscriptionError)
        -> TranscriptionBatch
}

public struct TranscriptionBatch: Sendable {
    public var results: [Track: Result<[TranscriptSegment], TranscriptionError>]
    /// 成功した音声のうち、認識できずに飛ばした範囲（その音声の頭からの秒）。
    public var gaps: [Track: [Range<Double>]]
    public var timings: Timings?

    public struct Timings: Sendable, Codable {
        package var workerPeakBytes: UInt64?
        package var microphoneWait: Duration?
        public var load: Duration = .zero
        public var inference: Duration = .zero
        public var postprocessing: Duration = .zero
        public init() {}
    }

    public init(
        results: [Track: Result<[TranscriptSegment], TranscriptionError>], gaps: [Track: [Range<Double>]] = [:],
        timings: Timings? = nil
    ) {
        self.results = results
        self.gaps = gaps
        self.timings = timings
    }
}

extension Transcribing {
    public func transcribeMeasured(_ tracks: [TrackAudio]) async throws(TranscriptionError)
        -> TranscriptionBatch
    {
        TranscriptionBatch(results: try await transcribe(tracks))
    }

    public func transcribeMeasured(_ tracks: [TrackAudio], hints: [String]) async throws(TranscriptionError)
        -> TranscriptionBatch
    {
        try await transcribeMeasured(tracks)
    }
}

// MARK: - 話者分離と声の特徴

public enum DiarizationError: Error, Sendable, Equatable {
    case modelMissing([String])
    case modelLoadFailed(String)
    case trackFailed(String)
    case cancelled
}

/// 話者分離と声の特徴。音声ごとに、ラベルに前置きの無い結果を返す。
/// 声の特徴のモデルが無いか失敗したときは、声の無い結果を返す（名前の自動の当てはめだけが止まる）。
public protocol Diarizing: Sendable {
    func diarize(_ tracks: [TrackAudio]) async throws(DiarizationError)
        -> [Track: Result<Diarization, DiarizationError>]
    func diarizeMeasured(_ tracks: [TrackAudio]) async throws(DiarizationError) -> DiarizationBatch
}

public struct DiarizationBatch: Sendable {
    public let results: [Track: Result<Diarization, DiarizationError>]
    public let timings: Timings?
    public struct Timings: Sendable {
        public var load: Duration = .zero
        public var inference: Duration = .zero
        public var embeddings: Duration = .zero
        /// `embeddings` の内訳。測れない実装では nil。
        package var voice: Voice?
        public init() {}
    }

    /// 声の特徴の抽出の内訳。`load + prepare + inference` が、おおよそ `embeddings` になる。
    package struct Voice: Sendable, Equatable {
        package var load: Duration = .zero
        /// 推論以外（印と音声の準備、集計）。
        package var prepare: Duration = .zero
        package var inference: Duration = .zero
        /// 最初の 1 回の推論。`inference` に含まれる。
        package var firstInference: Duration?
        /// 計算の対象になった話者が 0・1・2・3 人だった区切りの数。
        package var windows = [Int](repeating: 0, count: 4)
        package init() {}
    }
    public init(results: [Track: Result<Diarization, DiarizationError>], timings: Timings? = nil) {
        self.results = results
        self.timings = timings
    }
}

extension Diarizing {
    public func diarizeMeasured(_ tracks: [TrackAudio]) async throws(DiarizationError) -> DiarizationBatch {
        DiarizationBatch(results: try await diarize(tracks))
    }
}

// MARK: - 議事録を書く LLM

public enum WriterError: Error, Sendable, Equatable {
    /// 送り先が 127.0.0.1 ではない。
    case endpointNotLocal
    case connectionFailed(String)
    case httpStatus(Int)
    /// 何も届かない状態が続いた。
    case idleTimeout
    /// 合計の時間を超えた。
    case totalTimeout
    /// 出力の上限で途中で切れた（`finish_reason == "length"`）。
    case truncated
    case emptyResponse
    case malformedResponse
    case cancelled
}

public struct WrittenMinutes: Sendable {
    public package(set) var text: String
    package var serverStart: Duration?
    package var firstContent: Duration?
    package var remaining: Duration?
    package var serverStop: Duration?
    /// 用語の判定（用語集があり、候補が見つかったときだけ）。
    package var review: Duration?
    package var glossarySearch: Duration?
    package var glossaryOverlap: Duration?

    public init(text: String) { self.text = text }
}

public protocol MinutesWriting: Sendable {
    func write(_ prompt: Prompt) async throws(WriterError) -> String
    func writeMeasured(_ prompt: Prompt) async throws(WriterError) -> WrittenMinutes
    /// 短い判定を先に聞き、その答え（失敗したら nil）から作った依頼文で議事録を書く。
    func writeMeasured(review: Prompt, then: @Sendable (String?) -> Prompt) async throws(WriterError) -> WrittenMinutes
}

/// サーバーの準備と用語候補の検索を重ねられる実装。判定は認証と検索が両方終わってから行う。
package protocol PreparingMinutesWriter: MinutesWriting {
    func writeMeasured(preparing: @escaping @Sendable () -> Prompt?, then: @Sendable (String?) -> Prompt)
        async throws(WriterError) -> WrittenMinutes
}

extension MinutesWriting {
    public func writeMeasured(_ prompt: Prompt) async throws(WriterError) -> WrittenMinutes {
        WrittenMinutes(text: try await write(prompt))
    }

    public func writeMeasured(review: Prompt, then: @Sendable (String?) -> Prompt) async throws(WriterError)
        -> WrittenMinutes
    {
        let reply = try? await write(review)
        return try await writeMeasured(then(reply))
    }
}
