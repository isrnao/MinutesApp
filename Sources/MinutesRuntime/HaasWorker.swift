import Darwin
import Foundation
import MinutesCore

/// speech.cpp の worker プロトコル4。呼び出し中の会議以外から共有しない。
final class HaasWorker {
    /// 失敗の届く範囲。`track` は送った区間だけの失敗で、ワーカーは次の要求に使える。`worker` なら、もう使わない。
    enum Failure: Error, Equatable {
        case track(String)
        case worker(String)
        case cancelled
    }

    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let exited = DispatchSemaphore(value: 0)
    private let timeout: Duration
    private var timer: (any DispatchSourceTimer)?
    private var pending = Data()

    var isRunning: Bool { process.isRunning }

    /// 取り消しはそのまま伝え、種類の付いていない失敗はワーカー全体の故障にする。
    static func classify(_ error: any Error) -> Failure {
        if error is CancellationError { return .cancelled }
        if let failure = error as? Failure { return failure }
        if let error = error as? TranscriptionError {
            switch error {
            case .cancelled: return .cancelled
            case .trackFailed(let reason): return .track(reason)
            case .modelLoadFailed(let reason): return .worker(reason)
            case .modelMissing: return .worker("HaasWorker")
            }
        }
        return .worker("HaasWorker")
    }

    init(process: Process, assets: HaasAssets, timeout: Duration = Tuning.haasRequestTimeout) throws {
        self.timeout = timeout
        self.process = process
        let request = Pipe()
        let response = Pipe()
        input = request.fileHandleForWriting
        output = response.fileHandleForReading
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw Failure.worker("HaasPipe")
        }
        process.executableURL = assets.executable
        process.arguments = ["worker", assets.model.path, "--device", "MTL0"]
        process.standardInput = request
        process.standardOutput = response
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
        arm()
    }

    // 起動と各要求に別々の期限を設ける。応答後の無音区間やマイクの準備待ちは含めない。
    private func arm() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.setEventHandler { [process] in
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        }
        timer.schedule(deadline: .now() + timeout.dispatchInterval)
        self.timer = timer
        timer.activate()
    }

    private func disarm() {
        timer?.cancel()
        timer = nil
    }

    func stop() {
        disarm()
        try? input.close()
        try? output.close()
        if process.isRunning {
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + Tuning.childProcessKillGrace.dispatchInterval)
        }
    }

    func finish() throws {
        try input.close()
        guard exited.wait(timeout: .now() + Tuning.asrWorkerExitGrace.dispatchInterval) == .success,
            process.terminationReason == .exit, process.terminationStatus == 0
        else { throw Failure.worker("HaasExit") }
    }

    private func receive<T: Decodable>(_ type: T.Type) throws -> T {
        while true {
            if let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                pending.removeSubrange(...newline)
                do {
                    return try JSONDecoder().decode(type, from: line)
                } catch {
                    // JSON として読めない行は、ワーカーの応答の不整合。
                    throw Failure.worker("HaasResponse")
                }
            }
            // 区間は最長30秒。改行が来ない壊れた応答を無制限にためない。
            guard pending.count < 4 * 1024 * 1024 else { throw Failure.worker("HaasOversize") }
            var buffer = [UInt8](repeating: 0, count: 65536)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw Failure.worker("HaasEOF") }
            pending.append(contentsOf: buffer.prefix(count))
        }
    }

    private func send(_ message: [String: Any]) throws {
        do {
            var line = try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
            line.append(10)
            try input.write(contentsOf: line)
        } catch {
            throw Failure.worker("HaasWrite")
        }
    }

    private struct Ready: Decodable {
        struct Model: Decodable {
            let name: String
            let device: String
            let weightType: String
            enum CodingKeys: String, CodingKey {
                case name, device
                case weightType = "weight_type"
            }
        }
        let type: String
        let `protocol`: Int
        let version: String
        let model: Model
    }

    func ready() throws {
        defer { disarm() }
        let reply = try receive(Ready.self)
        guard reply.type == "ready", reply.protocol == 4, reply.version == "0.20.1",
            reply.model.name == "Haas-ja-v1.5", reply.model.device == "MTL0", reply.model.weightType == "Q8_0"
        else { throw Failure.worker("HaasVersion") }
    }

    struct Response: Decodable {
        struct Token: Decodable {
            let text: String
            let start: Double
            let end: Double
        }
        struct Issue: Decodable {
            let code: String?
        }
        let id: String
        let type: String
        let stop: String?
        let text: String?
        let tokens: [Token]?
        let untimed: String?
        let error: Issue?

        /// 要求の内容だけが断られたことを示す種類。機器・メモリ・内部の故障や知らない種類は、次の要求でも続くとみなす。
        private static let refusals: Set = ["invalid_argument", "unsupported", "out_of_range"]

        func words(offset: Int, count: Int) throws -> [WordTiming] {
            if type == "error" {
                let code = error?.code ?? "HaasRequest"
                throw Self.refusals.contains(code) ? Failure.track(code) : Failure.worker(code)
            }
            // 上限で止まった認識も、その区間だけの失敗。本文とトークンは揃っていても使わない。
            if type == "end", stop == "model_limit" { throw Failure.track("HaasLimit") }
            let rate = Double(HaasTranscriber.rate)
            let base = Double(offset) / rate
            let duration = Double(count) / rate
            let pieces = tokens ?? []
            guard type == "end", stop == "complete", untimed == nil, let text,
                pieces.map(\.text).joined() == text
            else { throw Failure.worker("HaasIncomplete") }
            var previous = 0.0
            return try pieces.map { token in
                guard previous <= token.start, token.start <= token.end, token.end <= duration + 0.001
                else { throw Failure.worker("HaasTiming") }
                previous = token.start
                return WordTiming(
                    word: token.text, start: base + min(token.start, duration), end: base + min(token.end, duration))
            }
        }
    }

    /// ヒントがあれば、同じ区間をヒント付きでもう一度認識し、用語に当たる所だけを写す。ワーカーは時刻とヒントの
    /// 同時の指定を断る（ヒントは復号の後で文字を書き直すので、時刻が付かない）。ヒントが空なら要求は 1 回だけ。
    func recognize(_ pcm: [Int16], id: String, offset: Int, hints: [String] = []) throws -> [WordTiming] {
        let words = try request(pcm, id: id, options: ["timestamps": true]).words(offset: offset, count: pcm.count)
        guard !hints.isEmpty, words.contains(where: { !$0.word.isEmpty }) else { return words }
        let hinted = try request(
            pcm, id: "\(id)-hints",
            options: [
                "keywords": hints.joined(separator: "\n"), "keywords_alpha": Tuning.transcriptionHintStrength,
            ])
        // ヒント付きの認識だけが断られたときは、時刻の付いた結果をそのまま使う。
        guard hinted.type == "end", hinted.stop == "complete", let text = hinted.text else { return words }
        return TranscriptionHints.apply(hints, from: text, to: words)
    }

    private func request(_ pcm: [Int16], id: String, options: [String: Any]) throws -> Response {
        arm()
        defer { disarm() }
        // arm64 では Int16 のバイト順がワーカーの要求するリトルエンディアンと一致する。
        try pcm.withUnsafeBytes { bytes in
            for i in stride(from: 0, to: bytes.count, by: 64000) {
                let encoded = Data(bytes[i..<min(i + 64000, bytes.count)]).base64EncodedString()
                try send(["type": "chunk", "id": id, "seq": i / 64000, "pcm": encoded])
            }
        }
        let message: [String: Any] = [
            "type": "transcribe", "id": id, "sample_rate": HaasTranscriber.rate,
            "language": "ja", "transcript_mode": "verbatim",
        ]
        try send(message.merging(options) { $1 })
        while true {
            let reply = try receive(Response.self)
            guard reply.id == id else { throw Failure.worker("HaasID") }
            if reply.type == "progress" { continue }
            if reply.type == "cancelled" { throw Failure.cancelled }
            return reply
        }
    }
}
