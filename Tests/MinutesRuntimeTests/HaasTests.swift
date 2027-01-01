import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline
@testable import MinutesRuntime

/// 子プロセスの起動が重なると、300 ミリ秒の期限を確かめるテストが起動の途中で切れるので、順に流す。
@Suite(.serialized) struct HaasTests {
    @Test func quantizationAndWindowBoundary() {
        let floats: [Float] = [-2, -1, -0.5, 0, 0.5, 1, 2, .nan, .infinity]
        #expect(floats.map(HaasTranscriber.pcm) == [-32768, -32768, -16384, 0, 16384, 32767, 32767, 0, 0])
        let rate = HaasTranscriber.rate
        var samples = [Float](repeating: 0.25, count: rate * 31)
        samples.replaceSubrange(25 * rate..<(25 * rate + 1600), with: repeatElement(0, count: 1600))
        #expect(HaasTranscriber.windowEnd(samples, start: 0, limit: 30) == 25 * rate)
        #expect(HaasTranscriber.windowEnd(samples, start: 25 * rate, limit: 30) == samples.count)
    }

    /// 区間ごとに一時オブジェクトを解放する。区切りは隙間なく並び、無音だけの区間は送らない。
    @Test func windowsReleaseTemporariesBeforeTheNextRequest() throws {
        final class Temporary {}
        weak var previous: Temporary?
        let rate = HaasTranscriber.rate
        var samples = [Float](repeating: 0.25, count: rate * 100)
        samples.replaceSubrange(30 * rate..<(60 * rate), with: repeatElement(0, count: 30 * rate))
        var ranges: [Range<Int>] = []
        var leftovers = 0
        let words = try HaasTranscriber.words(in: samples, limit: 30) { block, offset in
            if previous != nil { leftovers += 1 }
            let temporary = Temporary()
            previous = temporary
            _ = Unmanaged.passRetained(temporary).autorelease()
            ranges.append(offset..<(offset + block.count))
            return [WordTiming(word: "\(ranges.count)", start: 0, end: 1)]
        }
        #expect(leftovers == 0)
        #expect(previous == nil)
        // 40〜60秒の区間は無音だけなので送らない。
        #expect(ranges == [0..<20, 20..<40, 60..<80, 80..<100].map { $0.lowerBound * rate..<$0.upperBound * rate })
        #expect(words.map(\.word) == ["1", "2", "3", "4"])
    }

    @Test func responsePreservesTextAndOffset() throws {
        let json =
            #"{"id":"1","type":"end","stop":"complete","text":"原さん","tokens":[{"text":"原","start":0,"end":0.2},{"text":"さん","start":0.2,"end":1}]}"#
        let response = try JSONDecoder().decode(HaasWorker.Response.self, from: Data(json.utf8))
        let words = try response.words(offset: 32000, count: 16000)
        #expect(words.map(\.word).joined() == "原さん")
        #expect(words.first?.start == 2)
        #expect(words.last?.end == 3)
        #expect(throws: HaasWorker.Failure.worker("HaasTiming")) {
            try response.words(offset: 0, count: 8000)
        }
        let limited = try JSONDecoder().decode(
            HaasWorker.Response.self,
            from: Data(json.replacingOccurrences(of: "complete", with: "model_limit").utf8))
        #expect(throws: HaasWorker.Failure.track("HaasLimit")) {
            try limited.words(offset: 0, count: 16000)
        }
        let mismatched = try JSONDecoder().decode(
            HaasWorker.Response.self, from: Data(json.replacingOccurrences(of: "原さん", with: "別の語").utf8))
        #expect(throws: HaasWorker.Failure.worker("HaasIncomplete")) {
            try mismatched.words(offset: 0, count: 16000)
        }
        let refused = try JSONDecoder().decode(
            HaasWorker.Response.self,
            from: Data(#"{"id":"1","type":"error","error":{"code":"invalid_argument"}}"#.utf8))
        #expect(throws: HaasWorker.Failure.track("invalid_argument")) {
            try refused.words(offset: 0, count: 16000)
        }
    }

    /// 相手側の2区間目だけが失敗したとき、要求が断られただけなら残りの区間ともう一方を使い、
    /// 機器・メモリ・内部の故障と知らない種類なら、会議全体を止めて次を送らない。
    @Test(arguments: ["model_limit", "out_of_range", "device", "out_of_memory", "internal", "model_file", "unknown"])
    func oneFailedWindow(kind: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("worker")
        let log = dir.appendingPathComponent("requests")
        let failure =
            kind == "model_limit"
            ? #""type":"end","stop":"model_limit","text":"い","tokens":[{"text":"い","start":0,"end":0.05}]"#
            : #""type":"error","error":{"code":"\#(kind)","option":null,"message":"x"}"#
        let script = """
            #!/bin/sh
            echo '{"type":"ready","protocol":4,"version":"0.20.1","model":{"name":"Haas-ja-v1.5","device":"MTL0","weight_type":"Q8_0"}}'
            count=0
            while IFS= read -r line; do
              case "$line" in *'"type":"transcribe"'*) ;; *) continue ;; esac
              id=$(printf '%s' "$line" | /usr/bin/sed -n 's/.*"id":"\\([^"]*\\)".*/\\1/p')
              echo "$id" >> '\(log.path)'
              count=$((count + 1))
              if [ "$count" = 2 ]; then
                echo '{"id":"'"$id"'",\(failure)}'
              else
                echo '{"id":"'"$id"'","type":"end","stop":"complete","text":"あ","tokens":[{"text":"あ","start":0,"end":0.05}]}'
              fi
            done
            exit 0
            """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        var transcriber = HaasTranscriber(assets: .init(executable: helper, model: helper), limit: 30)
        transcriber.checksAssets = false
        // 一定の音量なので、上限の10秒前（20秒ごと）で3区間に切れる。
        let remote = TrackAudio(track: .remote, samples: [Float](repeating: 0.25, count: 16_000 * 65))
        let mic = TrackAudio(track: .local, samples: [Float](repeating: 0.25, count: 1600))
        func requests() throws -> [String] {
            try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        }

        guard ["model_limit", "out_of_range"].contains(kind) else {
            await #expect(throws: TranscriptionError.modelLoadFailed(kind)) {
                try await transcriber.transcribe([remote, mic], hints: [])
            }
            #expect(try requests() == ["app-0", "app-320000"])
            return
        }
        let batch = try await transcriber.transcribe([remote, mic], hints: [])
        #expect(try batch.results[.remote]?.get().map(\.start) == [0, 40])
        #expect(batch.gaps == [.remote: [20..<40]])
        #expect(try batch.results[.local]?.get().map(\.text) == ["あ"])
        #expect(try requests() == ["app-0", "app-320000", "app-640000", "mic-0"])
    }

    /// 実際のパイプで起動・認識の応答後の待機と、応答が無い次の要求を区別する。
    @Test func timeoutOnlyRunsWhileWaitingForReply() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("worker")
        let script = """
            #!/bin/sh
            echo '{"type":"ready","protocol":4,"version":"0.20.1","model":{"name":"Haas-ja-v1.5","device":"MTL0","weight_type":"Q8_0"}}'
            read -r chunk
            read -r request
            echo '{"id":"first","type":"end","stop":"complete","text":"","tokens":[]}'
            exec /bin/sleep 60
            """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        // 期限は子の起動にもかかる。全体を同時に流すと起動だけで 0.3 秒を超えたので、余裕を持たせる。
        let limit = Duration.seconds(2)
        let process = Process()
        let worker = try HaasWorker(
            process: process, assets: .init(executable: helper, model: helper),
            timeout: limit)
        defer { worker.stop() }
        try worker.ready()
        try await Task.sleep(for: limit * 1.25)
        try #require(process.isRunning)
        _ = try worker.recognize([100], id: "first", offset: 0)
        try await Task.sleep(for: limit * 1.25)
        try #require(process.isRunning)
        let start = ContinuousClock.now
        #expect(throws: (any Error).self) { try worker.recognize([100], id: "second", offset: 0) }
        // 混雑すると期限の処理が遅れるので、子が自分で終わる60秒より前に戻ったかで見分ける。
        #expect(ContinuousClock.now - start < .seconds(40))
    }

    /// ヒントが空なら時刻付きの要求を 1 回だけ。あればヒント付きをもう 1 回送り、用語に当たる所だけを写す。
    /// ヒント付きの要求が断られたら、時刻付きの結果を使う。
    @Test(arguments: ["none", "accepted", "refused"])
    func hintsAreSentSeparatelyFromTimestamps(scenario: String) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("worker")
        let log = dir.appendingPathComponent("requests")
        let second =
            scenario == "accepted"
            ? #"{"id":"a-hints","type":"end","stop":"complete","text":"VQJの会"}"#
            : #"{"id":"a-hints","type":"error","error":{"code":"invalid_argument"}}"#
        let script = """
            #!/bin/sh
            read -r chunk
            read -r request
            printf '%s\\n' "$request" >> '\(log.path)'
            echo '{"id":"a","type":"end","stop":"complete","text":"vqgjの会議","tokens":[{"text":"vq","start":0,"end":0.01},{"text":"gj","start":0.01,"end":0.02},{"text":"の会議","start":0.02,"end":0.03}]}'
            read -r chunk || exit 0
            read -r request
            printf '%s\\n' "$request" >> '\(log.path)'
            echo '\(second)'
            read -r rest
            exit 0
            """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let worker = try HaasWorker(process: Process(), assets: .init(executable: helper, model: helper))
        defer { worker.stop() }
        let pcm = [Int16](repeating: 100, count: 1600)
        let words = try worker.recognize(
            pcm, id: "a", offset: 16000, hints: scenario == "none" ? [] : ["VQJ", "PMO"])
        try worker.finish()

        #expect(words.map(\.word) == (scenario == "accepted" ? ["VQJ", "", "の会議"] : ["vq", "gj", "の会議"]))
        #expect(words.map(\.start) == [1, 1.01, 1.02])
        let requests = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
            try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? NSDictionary)
        }
        let common: [String: Any] = [
            "type": "transcribe", "sample_rate": 16000, "language": "ja", "transcript_mode": "verbatim",
        ]
        let timed = common.merging(["id": "a", "timestamps": true]) { $1 } as NSDictionary
        let hinted =
            common.merging(["id": "a-hints", "keywords": "VQJ\nPMO", "keywords_alpha": 2]) { $1 } as NSDictionary
        #expect(requests == (scenario == "none" ? [timed] : [timed, hinted]))
    }

    @Test func missingHaasFailsWithoutSubstitution() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let transcriber = HaasTranscriber(assets: .init(executable: missing, model: missing), limit: 30)
        await #expect(throws: TranscriptionError.modelLoadFailed("HaasAssets")) {
            try await transcriber.transcribe([TrackAudio(track: .single, samples: [0.1])], hints: [])
        }
    }

    /// 偽のワーカーで、トラック単位の失敗とワーカー全体の故障を分ける。直列と、エコー除去と重ねる経路の両方。
    @Test(
        arguments: ["serial", "overlap"], ["remote", "mic", "both", "crash", "mismatch", "timing", "timeout", "exit"])
    func trackFailureContinuesAndWorkerFailureStops(path: String, scenario: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("worker")
        let log = dir.appendingPathComponent("requests")
        let script = """
            #!/bin/sh
            echo '{"type":"ready","protocol":4,"version":"0.20.1","model":{"name":"Haas-ja-v1.5","device":"MTL0","weight_type":"Q8_0"}}'
            while IFS= read -r chunk; do
              IFS= read -r request || exit 1
              printf '%s\\n' "$request" >> '\(log.path)'
              id=$(printf '%s' "$request" | /usr/bin/sed -n 's/.*"id":"\\([^"]*\\)".*/\\1/p')
              case "$id" in
                app-*) track=app ;;
                mic-*) track=mic ;;
                *) track=other ;;
              esac
              if [ '\(scenario)' = crash ] && [ "$track" = app ]; then
                exit 1
              fi
              if [ '\(scenario)' = timeout ] && [ "$track" = app ]; then
                exec /bin/sleep 60
              fi
              if [ '\(scenario)' = mismatch ] && [ "$track" = app ]; then
                echo '{"id":"other","type":"end","stop":"complete","text":"","tokens":[]}'
                continue
              fi
              if [ '\(scenario)' = timing ] && [ "$track" = app ]; then
                echo '{"id":"'"$id"'","type":"end","stop":"complete","text":"あ","tokens":[{"text":"あ","start":0.2,"end":0.1}]}'
                continue
              fi
              fail=0
              if [ '\(scenario)' = remote ] && [ "$track" = app ]; then fail=1; fi
              if [ '\(scenario)' = mic ] && [ "$track" = mic ]; then fail=1; fi
              if [ '\(scenario)' = both ]; then fail=1; fi
              if [ "$fail" = 1 ]; then
                echo '{"id":"'"$id"'","type":"error","error":{"code":"invalid_argument"}}'
              else
                echo '{"id":"'"$id"'","type":"end","stop":"complete","text":"あ","tokens":[{"text":"あ","start":0,"end":0.05}]}'
              fi
            done
            if [ '\(scenario)' = exit ]; then exit 1; fi
            exit 0
            """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        var transcriber = HaasTranscriber(assets: .init(executable: helper, model: helper), limit: 30)
        transcriber.checksAssets = false
        // 期限には、偽のワーカーの起動も入る。短いと、負荷が高いときに要求を読む前に切れる。
        if scenario == "timeout" { transcriber.requestTimeout = .seconds(2) }
        let speech = [Float](repeating: 0.25, count: 1600)
        let remote = TrackAudio(track: .remote, samples: speech)
        let mic = TrackAudio(track: .local, samples: speech)

        func recognize() async throws -> TranscriptionBatch {
            if path == "overlap" {
                let (batch, _) = try await transcriber.transcribe(remote: remote, hints: []) {
                    PreparedMicrophone(audio: mic, effect: nil, removal: nil, warning: nil, seconds: 0)
                }
                return batch
            }
            return try await transcriber.transcribe([remote, mic], hints: [])
        }

        switch scenario {
        case "remote", "mic", "both":
            let batch = try await recognize()
            let remoteFailed = scenario != "mic"
            let micFailed = scenario != "remote"
            if remoteFailed {
                #expect(batch.results[.remote] == .failure(.trackFailed("invalid_argument")))
            } else {
                guard case .success(let lines) = batch.results[.remote] else {
                    Issue.record("相手側が成功していない")
                    return
                }
                #expect(lines.map(\.text) == ["あ"])
            }
            if micFailed {
                #expect(batch.results[.local] == .failure(.trackFailed("invalid_argument")))
            } else {
                guard case .success(let lines) = batch.results[.local] else {
                    Issue.record("マイク側が成功していない")
                    return
                }
                #expect(lines.map(\.text) == ["あ"])
            }
            let requests = try String(contentsOf: log, encoding: .utf8)
            #expect(requests.contains("\"id\":\"app-0\""))
            #expect(requests.contains("\"id\":\"mic-0\""))
        case "crash":
            await #expect(throws: TranscriptionError.modelLoadFailed("HaasEOF")) {
                try await recognize()
            }
            let requests = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            #expect(requests.contains("\"id\":\"app-0\""))
            #expect(!requests.contains("\"id\":\"mic-0\""))
        case "mismatch":
            await #expect(throws: TranscriptionError.modelLoadFailed("HaasID")) {
                try await recognize()
            }
            let requests = try String(contentsOf: log, encoding: .utf8)
            #expect(requests.contains("\"id\":\"app-0\""))
            #expect(!requests.contains("\"id\":\"mic-0\""))
        case "timing":
            await #expect(throws: TranscriptionError.modelLoadFailed("HaasTiming")) {
                try await recognize()
            }
            let requests = try String(contentsOf: log, encoding: .utf8)
            #expect(!requests.contains("\"id\":\"mic-0\""))
        case "timeout":
            let start = ContinuousClock.now
            await #expect(throws: TranscriptionError.modelLoadFailed("HaasEOF")) {
                try await recognize()
            }
            // 混雑すると期限の処理が遅れるので、子が自分で終わる60秒より前に戻ったかで見分ける。
            #expect(ContinuousClock.now - start < .seconds(40))
            let requests = try String(contentsOf: log, encoding: .utf8)
            #expect(requests.contains("\"id\":\"app-0\""))
            #expect(!requests.contains("\"id\":\"mic-0\""))
        case "exit":
            await #expect(throws: TranscriptionError.modelLoadFailed("HaasExit")) {
                try await recognize()
            }
        default:
            Issue.record("未知の場合")
        }
    }
}
