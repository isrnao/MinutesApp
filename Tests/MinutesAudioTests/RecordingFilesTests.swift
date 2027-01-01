import AVFoundation
import Foundation
import MinutesCore
import Testing
import os

@testable import MinutesAudio

@Suite(.serialized) struct RecordingFilesTests {
    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("minutes-wav-\(UUID().uuidString).wav")
    }

    @Test func writtenWAVIsReadableAndKeepsSamples() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try StreamingWAVWriter(url: url)
        let samples = (0..<20_000).map { Float(sin(Double($0) * 0.01) * 0.5) }
        try samples.withUnsafeBufferPointer { try writer.append($0) }
        try writer.appendSilence(frames: 1_000)
        try writer.close()
        let read = try AudioFileReader.readModelAudio(url)
        #expect(read.count == 21_000)
        #expect(abs(read[100] - samples[100]) < 1e-3)
        #expect(read[20_500] == 0)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
    }

    @Test func bufferedWriterNeverWaitsAndPadsOverflowOnStop() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try StreamingWAVWriter(url: url)
        let queue = DispatchQueue(label: "test.slow.disk")
        let output = CaptureOutput(writer: writer, capacity: 1, queue: queue)
        queue.suspend()
        output.receive([0.5, 0.25], at: 0)
        output.receive([0.75, 0.5], at: 2.0 / 16_000)
        queue.resume()
        #expect(!output.drain())
        try writer.close()
        let samples = try AudioFileReader.readModelAudio(url)
        #expect(samples.count == 4)
        #expect(samples.first ?? 0 > 0.49)
        #expect(samples.suffix(2) == [0, 0])
    }

    @Test func bufferedWriterFlushesInOrderAndKeepsCheckpoints() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try StreamingWAVWriter(url: url)
        let output = CaptureOutput(writer: writer)
        output.receive(Array(repeating: 0, count: 80_000), at: 0)
        #expect(!output.hasSound)
        output.receive([0.5], at: 6)
        #expect(output.hasSound)
        #expect(output.drain())
        #expect(output.longestSilenceSeconds == 5)
        #expect(try AudioFileReader.frameCount(url) == 80_000)
        try writer.close()
        let samples = try AudioFileReader.readModelAudio(url)
        #expect(samples.count == 96_001)
        #expect(samples.last ?? 0 > 0.49)
    }

    @Test func helpersBelongToTheOutermostApp() {
        let helper =
            "/Applications/Example Browser.app/Contents/Frameworks/Example Helper.app/Contents/MacOS/Example Helper"
        #expect(ProcessSelection.outermostApp(inPath: helper) == "/Applications/Example Browser.app")
        #expect(ProcessSelection.outermostApp(inPath: "/usr/libexec/exampled") == nil)
        #expect(ProcessSelection.owningApp(of: -1) == nil)
    }

    @Test func conversionFailurePadsTimelineWithoutDoubleFilling() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try StreamingWAVWriter(url: url)
        let output = CaptureOutput(writer: writer)
        let tone = [Float](repeating: 0.4, count: 1_600)
        output.receive(tone, at: 0)
        // 20ms でも、失った分は無音にして記録に残す。次の音の前の穴埋めと、二重には足さない。
        output.receiveDropped(frames: 320, at: 0.1)
        output.receive(tone, at: 0.12)
        #expect(!output.drain())
        try writer.close()
        let samples = try AudioFileReader.readModelAudio(url)
        #expect(samples.count == 1_600 + 320 + 1_600)
        #expect(samples[1_600..<1_920].allSatisfy { $0 == 0 })
        #expect(samples[1_920] > 0.3)
    }

    @Test func consecutiveConversionFailuresPadOnce() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try StreamingWAVWriter(url: url)
        let output = CaptureOutput(writer: writer)
        let tone = [Float](repeating: 0.4, count: 1_600)
        output.receive(tone, at: 0)
        output.receiveDropped(frames: 480, at: 0.1)
        output.receiveDropped(frames: 480, at: 0.13)
        output.receive(tone, at: 0.16)
        #expect(!output.drain())
        try writer.close()
        let samples = try AudioFileReader.readModelAudio(url)
        // 60ms = 960 標本。穴埋めと二重に足さない。
        #expect(samples.count == 1_600 + 960 + 1_600)
        #expect(samples[1_600..<2_560].allSatisfy { $0 == 0 })
        #expect(samples[2_560] > 0.3)
    }

    @Test func conversionFailureAtStartKeepsTheTimeline() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try StreamingWAVWriter(url: url)
        let output = CaptureOutput(writer: writer)
        output.receiveDropped(frames: 1_600, at: 0)
        output.receive([Float](repeating: 0.5, count: 1_600), at: 0.1)
        #expect(!output.drain())
        try writer.close()
        let samples = try AudioFileReader.readModelAudio(url)
        #expect(samples.count == 3_200)
        #expect(samples[0] == 0)
        #expect(samples[1_600] > 0.4)
    }

    @Test func conversionFailureAtEndPadsOnDrain() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try StreamingWAVWriter(url: url)
        let output = CaptureOutput(writer: writer)
        output.receive([Float](repeating: 0.5, count: 1_600), at: 0)
        output.receiveDropped(frames: 1_600, at: 0.1)
        #expect(!output.drain())
        try writer.close()
        let samples = try AudioFileReader.readModelAudio(url)
        #expect(samples.count == 3_200)
        #expect(samples[1_600] == 0)
        #expect(samples[3_199] == 0)
    }

    @Test func waitingForConverterOutputDoesNotAdvanceTheTimeline() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try StreamingWAVWriter(url: url)
        let output = CaptureOutput(writer: writer)
        output.receive([0.4, 0.4], at: 0)
        // 正常な出力待ちは receive も receiveDropped もしない。
        output.receive([0.4, 0.4], at: 2.0 / 16_000)
        #expect(output.drain())
        try writer.close()
        #expect(try AudioFileReader.readModelAudio(url).count == 4)
    }

    @Test func overlappingRebuildAndStopDiscardOldRetries() {
        let control = DispatchQueue(label: "test.control")
        let retry = CaptureRetry()
        let calls = OSAllocatedUnfairLock(initialState: [Int]())
        control.sync {
            retry.start(
                on: control, delays: [0],
                build: {
                    calls.withLock { $0.append(1) }
                    throw CaptureError.noInputDevice
                }, failed: { Issue.record("古い再試行が動いた") })
            retry.start(on: control, build: { calls.withLock { $0.append(2) } }, failed: {})
            retry.start(
                on: control, delays: [0],
                build: {
                    calls.withLock { $0.append(3) }
                    throw CaptureError.noInputDevice
                }, failed: { Issue.record("停止後に再試行した") })
            retry.cancel()
        }
        control.sync {}
        #expect(calls.withLock { $0 } == [1, 2, 3])
    }

    @Test func rebuildRetryRemembersGiveUpAndRecovery() {
        let control = DispatchQueue(label: "test.retry.status")
        let retry = CaptureRetry()
        let failures = OSAllocatedUnfairLock(initialState: 0)
        control.sync {
            retry.start(
                on: control, delays: [],
                build: {
                    retry.cancel()
                    throw CaptureError.noInputDevice
                }, failed: { Issue.record("停止後に打ち切った") })
            #expect(!retry.gaveUp && !retry.interrupted)
            retry.start(
                on: control, delays: [], build: { throw CaptureError.noInputDevice },
                failed: { failures.withLock { $0 += 1 } })
            #expect(retry.gaveUp && retry.interrupted)
            // 作り直せたら案内は消すが、間の音が欠けたことは残す。
            retry.start(on: control, delays: [], build: {}, failed: { Issue.record("成功したのに打ち切った") })
            #expect(!retry.gaveUp && retry.interrupted)
        }
        #expect(failures.withLock { $0 } == 1)
    }

    @Test func repairFixesHeaderAfterCrash() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        // 落ちた状態を真似る: 見出しは 0 バイトのまま、中身だけが書かれている。
        var data = StreamingWAVWriter.header(dataBytes: 0, sampleRate: 16_000)
        data.append(Data(repeating: 0x10, count: 32_000))
        try data.write(to: url)
        #expect(try WAVRepair.repair(url))
        #expect(try AudioFileReader.readModelAudio(url).count == 16_000)
        #expect(try !WAVRepair.repair(url))  // もう直っている
    }

    @Test func mixMatchesCurrentAppRules() {
        // 相手側が話している窓（RMS > 0.01）と、その後ろ 200ms のマイクは消える。
        let app = [Float](repeating: 0.5, count: 320) + [Float](repeating: 0, count: 16_000)
        let mic = [Float](repeating: 0.2, count: 16_320)
        let mixed = AudioMixing.mix(app: app, mic: mic, sampleRate: 16_000, micDelay: 0)
        #expect(mixed.count == 16_320)
        #expect(mixed[0] == 0.25)  // (0.5 + 0) / 2: マイクは抑制された
        #expect(mixed[320 * 10] == 0.0)  // 200ms 後まで抑制
        #expect(mixed[320 * 12] == 0.1)  // 抑制の外: (0 + 0.2) / 2
    }

    @Test func mixShiftsLateMicAndKeepsLongerTail() {
        let mixed = AudioMixing.mix(
            app: [Float](repeating: 0, count: 1_000), mic: [Float](repeating: 0.4, count: 1_000), sampleRate: 16_000,
            micDelay: 0.01)
        // マイクの先頭に 160 標本の 0。相手側は無音なので抑制は無い。
        #expect(mixed.count == 1_160)
        #expect(mixed[100] == 0)
        #expect(mixed[500] == 0.2)
        #expect(mixed[1_100] == 0.4)
    }

    @Test func soundIsPlacedOnTheRecordingTimeline() {
        var timeline = TrackTimeline(sampleRate: 16_000)
        let times = [0.02, 1.04, 5.04, 5.5, 3_606.04]
        let positions = times.map { timeline.place(16_000, at: $0) }
        #expect(
            positions == [
                320,  // 最初の音は、短い遅れでも正確に置く（2 本の音のそろい方が決まる）
                16_320,  // 20ms の揺れは、前の音に続ける
                80_640,  // 3 秒の空白のあと
                96_640,  // 早く届いても、前の音に重ねない
                57_696_640,  // 起きている間の空白は、長くても空ける
            ])
        #expect(timeline.end == 57_696_640 + 16_000)
    }

    /// 相手が何分あとに話し始めても、作り直しに何分かかっても、2 本の同じ時刻の音は同じ位置に入る。
    @Test func bothTracksStayAlignedAcrossLongSilences() throws {
        let time = OSAllocatedUnfairLock(initialState: RecordingClock.Reading(elapsed: 5_000, awake: 900))
        let clock = RecordingClock(read: { time.withLock { $0 } })
        func advance(_ seconds: Double, asleep: Bool = false) {
            time.withLock {
                $0.elapsed += seconds
                if !asleep { $0.awake += seconds }
            }
        }
        let urls = [temporaryURL(), temporaryURL()]
        defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
        let writers = try urls.map { try StreamingWAVWriter(url: $0) }
        let (remote, mic) = (CaptureOutput(writer: writers[0]), CaptureOutput(writer: writers[1]))
        let tone = [Float](repeating: 0.5, count: 1_600)
        advance(0.25)
        mic.receive(tone, at: clock.now())
        advance(119.75)
        let heard = clock.now()
        #expect(heard == 120)
        for output in [remote, mic] { output.receive(tone, at: heard) }
        // 相手側だけが 660 秒とぎれ、マイクは 590 秒とぎれる。
        advance(70)
        mic.receive(tone, at: clock.now())
        advance(590)
        for output in [remote, mic] { output.receive(tone, at: clock.now()) }
        // 5 分のスリープは残し、8 時間のスリープは両方から省く。
        advance(300, asleep: true)
        for output in [remote, mic] { output.receive(tone, at: clock.now()) }
        advance(8 * 3_600, asleep: true)
        mic.receive(tone, at: clock.now())
        advance(1)
        for output in [remote, mic] { output.receive(tone, at: clock.now()) }
        #expect(abs(clock.now() - 1_081) < 0.001)
        for (output, writer) in zip([remote, mic], writers) {
            #expect(output.drain())
            try writer.close()
        }
        let samples = try urls.map { try AudioFileReader.readModelAudio($0) }
        for read in samples {
            #expect(read.count == 1_081 * 16_000 + 1_600)
            for second in [120, 780, 1_080 + 1] {
                #expect(read[second * 16_000] > 0.4 && read[second * 16_000 - 1] == 0)
            }
        }
        #expect(samples[1][4_000] > 0.4 && samples[1][3_999] == 0)
    }

    /// 書けない間の音は無音になり、また書けるようになった後の音は元の時刻に入る。途中まで書けた音は残さない。
    @Test func soundAfterAFailedWriteKeepsItsTime() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let isFull = OSAllocatedUnfairLock(initialState: false)
        let writer = try StreamingWAVWriter(url: url) { handle, data in
            guard isFull.withLock({ $0 }) else { return try handle.write(contentsOf: data) }
            try handle.write(contentsOf: data.prefix(1_001))
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let queue = DispatchQueue(label: "test.full.disk")
        let output = CaptureOutput(writer: writer, queue: queue)
        func second(_ index: Int) {
            output.receive([Float](repeating: 0.5, count: 16_000), at: Double(index))
        }
        for index in 0..<4 { second(index) }
        queue.sync {}
        #expect(!output.isFailingToSave)
        isFull.withLock { $0 = true }
        for index in 4..<8 { second(index) }
        queue.sync {}
        #expect(output.isFailingToSave)
        isFull.withLock { $0 = false }
        for index in 8..<12 { second(index) }
        queue.sync {}
        #expect(!output.isFailingToSave)
        isFull.withLock { $0 = true }
        second(12)
        #expect(!output.drain())
        try writer.close()
        let samples = try AudioFileReader.readModelAudio(url)
        #expect(samples.count == 13 * 16_000)
        #expect(samples[..<(4 * 16_000)].allSatisfy { $0 > 0.49 })
        #expect(samples[(4 * 16_000)..<(8 * 16_000)].allSatisfy { $0 == 0 })
        #expect(samples[(8 * 16_000)..<(12 * 16_000)].allSatisfy { $0 > 0.49 })
        #expect(samples[(12 * 16_000)...].allSatisfy { $0 == 0 })
    }
}
