import AVFoundation
import Foundation
import MinutesCore
import Testing

@testable import Gijineko
@testable import MinutesPipeline

/// 実際の `AVPlayer` を、音を消して動かす。
@MainActor
@Suite(.serialized) struct PlaybackEngineTests {
    private func model() -> PlaybackModel {
        var environment = PlaybackModel.Environment()
        environment.makeEngine = { AVPlaybackEngine(muted: true) }
        return PlaybackModel(environment: environment)
    }

    /// 会議ごとに 1 本だけの録音（ミックス）を持つ。
    private func meeting(_ box: SampleFolder, seconds: Double, beeps: [Double] = []) throws -> SavedMeeting {
        let name = try box.add("音", kinds: [.minutes, .transcript, .metadata])
        try SampleFolder.writeAudio(to: box.url(.mixAudio, name), seconds: seconds, beeps: beeps)
        return try box.meeting(name)
    }

    /// 頼んだ位置から鳴っているか。混み合うと待つ間に先へ進むので、上限は経った時間で決める。
    private func isPlaying(
        _ model: PlaybackModel, from start: Double, since asked: ContinuousClock.Instant, rate: Double = 1
    ) -> Bool {
        let elapsed = (ContinuousClock.now - asked) / .seconds(1)
        return (start...(start + elapsed * rate + 0.5)).contains(model.position)
    }

    @Test func playsSeeksAndEnds() async throws {
        let box = try SampleFolder()
        defer { box.remove() }
        let model = model()
        defer { model.close() }
        model.load(try meeting(box, seconds: 20))
        try await waitUntil { model.phase == .ready }
        #expect(model.duration == 20)
        // 読み込む前に頼んだ移動も、鳴り始める前に済ませる。
        model.seek(to: 12)
        var asked = ContinuousClock.now
        model.play()
        try await waitUntil { model.phase == .playing && model.position > 12.05 }
        #expect(isPlaying(model, from: 12, since: asked))
        for target in [3.0, 15.5, 7.25] {
            asked = .now
            model.seek(to: target)
            #expect(model.position == target)
            try await waitUntil { model.position > target + 0.05 }
            #expect(isPlaying(model, from: target, since: asked))
        }
        model.pause()
        let stopped = model.position
        try await Task.sleep(for: .milliseconds(400))
        #expect(model.position == stopped)
        model.setRate(2)
        #expect(model.phase == .paused)
        model.seek(to: 19)
        model.play()
        try await waitUntil { model.phase == .ended }
        #expect(model.position == 20)
        #expect(!model.wantsPlay)
        // 末尾の次は、先頭から。
        asked = .now
        model.play()
        try await waitUntil { model.phase == .playing && model.position > 0.05 }
        #expect(isPlaying(model, from: 0, since: asked, rate: 2))
    }

    /// 移動した先で最初に読まれる標本が、頼んだ時刻のものか。既知の時刻の音で確かめる。
    @Test func seeksToTheRequestedSample() async throws {
        let box = try SampleFolder()
        defer { box.remove() }
        let url = box.root.appendingPathComponent("long.wav")
        // 1 時間を超える位置も見る。
        let beeps = [0.5, 750.0, 3_661.0]
        try SampleFolder.writeAudio(to: url, seconds: 3_700, beeps: beeps)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVURLAsset(url: url, options: AudioProbe.options)))
        let item = try #require(player.currentItem)
        try await waitUntil { item.status == .readyToPlay }
        let file = try AVAudioFile(forReading: url)
        for beep in beeps {
            let target = CMTime(seconds: beep, preferredTimescale: 48_000)
            #expect(await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero))
            let reached = player.currentTime().seconds
            #expect(abs(reached - beep) <= 0.25)
            // その位置の少し後ろには音があり、少し前には無い。
            func level(at seconds: Double) throws -> Float {
                file.framePosition = AVAudioFramePosition(max(0, seconds) * 16_000)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 800))
                try file.read(into: buffer, frameCount: 800)
                let samples = try #require(buffer.floatChannelData?[0])
                return (0..<Int(buffer.frameLength)).map { abs(samples[$0]) }.max() ?? 0
            }
            #expect(try level(at: reached + 0.02) > 0.1)
            #expect(try level(at: reached - 0.2) < 0.01)
        }
        player.replaceCurrentItem(with: nil)
    }

    @Test func explainsUnusableFiles() async throws {
        let box = try SampleFolder()
        defer { box.remove() }
        let name = try box.add("音", kinds: [.minutes, .mixAudio, .metadata])
        let url = box.url(.mixAudio, name)
        func probe() async throws -> Result<Double, AudioProblem> {
            await AudioProbe.duration(of: try #require(try box.meeting(name).files[.mixAudio]))
        }
        #expect(try await probe() == .failure(.unreadable))
        try SampleFolder.writeAudio(to: url, seconds: 0)
        #expect(try await probe() == .failure(.empty))
        try SampleFolder.writeAudio(to: url, seconds: 1)
        #expect(try await probe() == .success(1))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        #expect(try await probe() == .failure(.noPermission))
        let stale = try #require(try box.meeting(name).files[.mixAudio])
        try FileManager.default.removeItem(at: url)
        #expect(await AudioProbe.duration(of: stale) == .failure(.missing))
    }

    /// 開いたファイルは、会議を替えるか手放したら閉じる。
    @Test func releasesFilesAfterManySwitches() async throws {
        let box = try SampleFolder()
        defer { box.remove() }
        let meetings = [try meeting(box, seconds: 5), try meeting(box, seconds: 5)]
        let model = model()
        func openFiles() -> Int {
            (0..<Int32(getdtablesize())).prefix(4_096).count { descriptor in
                var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                guard fcntl(descriptor, F_GETPATH, &path) == 0 else { return false }
                return String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                    .contains(box.root.lastPathComponent)
            }
        }
        for index in 0..<20 {
            model.load(meetings[index % 2])
            try await waitUntil { model.phase == .ready }
            model.play()
            try await waitUntil { model.phase == .playing }
        }
        #expect(openFiles() <= 2)
        model.release()
        try await waitUntil { openFiles() == 0 }
        // 手放した後なら、ゴミ箱へ移しても続きの状態が壊れない。
        #expect(!model.wantsPlay)
        model.close()
    }
}
