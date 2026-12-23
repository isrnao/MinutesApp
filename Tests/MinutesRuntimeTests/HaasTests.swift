import Foundation
import MinutesCore
import Testing

@testable import MinutesRuntime

@Suite struct HaasTests {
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
        #expect(throws: TranscriptionError.trackFailed("HaasTiming")) {
            try response.words(offset: 0, count: 8000)
        }
        for bad in [
            json.replacingOccurrences(of: "complete", with: "model_limit"),
            json.replacingOccurrences(of: "原さん", with: "別の語"),
        ] {
            let invalid = try JSONDecoder().decode(HaasWorker.Response.self, from: Data(bad.utf8))
            #expect(throws: TranscriptionError.trackFailed("HaasIncomplete")) {
                try invalid.words(offset: 0, count: 16000)
            }
        }
    }

    /// 実際のパイプで起動・認識の応答後の待機と、応答が無い次の要求を区別する。
    @Test func timeoutOnlyRunsWhileWaitingForReply() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("worker")
        let script = """
            #!/bin/sh
            echo '{"type":"ready","protocol":4,"version":"0.19.0","model":{"name":"Haas-ja-v1.5","device":"MTL0","weight_type":"Q8_0"}}'
            read -r chunk
            read -r request
            echo '{"id":"first","type":"end","stop":"complete","text":"","tokens":[]}'
            exec /bin/sleep 60
            """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let process = Process()
        let worker = try HaasWorker(
            process: process, assets: .init(executable: helper, model: helper),
            timeout: .milliseconds(300))
        defer { worker.stop() }
        try worker.ready()
        try await Task.sleep(for: .milliseconds(450))
        try #require(process.isRunning)
        _ = try worker.recognize([100], id: "first", offset: 0)
        try await Task.sleep(for: .milliseconds(450))
        try #require(process.isRunning)
        let start = ContinuousClock.now
        #expect(throws: (any Error).self) { try worker.recognize([100], id: "second", offset: 0) }
        // 混雑すると期限の処理が遅れるので、子が自分で終わる60秒より前に戻ったかで見分ける。
        #expect(ContinuousClock.now - start < .seconds(40))
    }

    @Test func missingHaasFailsWithoutSubstitution() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let transcriber = HaasTranscriber(assets: .init(executable: missing, model: missing), limit: 30)
        await #expect(throws: TranscriptionError.modelLoadFailed("HaasAssets")) {
            try await transcriber.transcribe([TrackAudio(track: .single, samples: [0.1])])
        }
    }
}
