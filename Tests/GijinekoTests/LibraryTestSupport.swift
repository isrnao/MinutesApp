import Foundation
import MinutesAudio
import MinutesCore
import Testing

@testable import Gijineko
@testable import MinutesPipeline

/// 架空の会議を、アプリが保存する形で一時フォルダに置く。
struct SampleFolder {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("gijineko-\(UUID().uuidString)")
    static let start = Date(timeIntervalSince1970: 1_798_419_600)
    static let transcript = "[00:00] A: おはようございます。\n[00:02] B: 13:00 からです。\n[00:04] A: はい。"

    var output: OutputFolder { OutputFolder(root: root) }
    var library: MeetingLibrary { MeetingLibrary(root: root) }

    init() throws {
        for folder in [output.minutesDirectory, output.recordingsDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
    func url(_ kind: MeetingFileKind, _ name: String) -> URL { library.locations(of: kind, name: name)[0] }
    func meeting(_ name: String) throws -> SavedMeeting { try #require(library.meeting(named: name)) }

    @discardableResult
    func add(
        _ title: String, minute: Int = 0, id: UUID = UUID(), kinds: [MeetingFileKind] = MeetingFileKind.allCases,
        delay: Double = 0, audio: Data = Data(count: 100)
    ) throws -> String {
        let start = Self.start.addingTimeInterval(Double(minute) * 60)
        let name = OutputNaming.basename(title: title, start: start, id: id)
        for kind in kinds {
            switch kind {
            case .minutes:
                let text = "# \(title)\n\n## 要約\n\n[00:02] は時刻の例。" + OutputFolder.transcriptSeparator + Self.transcript
                try Data(text.utf8).write(to: url(kind, name))
            case .transcript: try Data(Self.transcript.utf8).write(to: url(kind, name))
            case .appAudio, .micAudio, .mixAudio: try audio.write(to: url(kind, name))
            case .metadata:
                try RecordingMetadata(
                    title: title, appName: "架空", startedAt: start, stoppedAt: start.addingTimeInterval(60),
                    micDelaySeconds: delay, files: RecordingFiles(directory: output.recordingsDirectory, name: name)
                ).write(to: url(kind, name))
            }
        }
        return name
    }

    /// 既知の時刻だけに短い音を入れた WAV。
    static func writeAudio(to url: URL, seconds: Double, beeps: [Double] = []) throws {
        let rate = ModelAudio.sampleRate
        let writer = try StreamingWAVWriter(url: url, checkpoint: false)
        var frame = 0
        for beep in beeps {
            try writer.appendSilence(frames: Int(beep * Double(rate)) - frame)
            let tone = (0..<(rate / 10)).map { Float(sin(Double($0) * 0.4)) * 0.3 }
            try tone.withUnsafeBufferPointer { try writer.append($0) }
            frame = Int(beep * Double(rate)) + tone.count
        }
        try writer.appendSilence(frames: Int(seconds * Double(rate)) - frame)
        try writer.close()
    }
}

/// 音を出さない部品。知らせと移動の終わりは、テストから届ける。
@MainActor final class FakeEngine: PlaybackEngine {
    var onEvent: ((PlaybackEvent) -> Void)?
    var currentTime = 0.0
    private(set) var url: URL?
    private(set) var isPlaying = false
    private(set) var rate = 1.0
    private(set) var loads = 0
    private(set) var plays = 0
    private(set) var seeks: [Double] = []
    private var completions: [@MainActor (Bool) -> Void] = []

    func load(_ url: URL) {
        self.url = url
        loads += 1
        currentTime = 0
    }
    func unload() { (url, isPlaying) = (nil, false) }
    func play(rate: Double) {
        (isPlaying, self.rate) = (true, rate)
        plays += 1
    }
    func pause() { isPlaying = false }
    func setRate(_ rate: Double) { self.rate = rate }
    func seek(to seconds: Double, completion: @escaping @MainActor (Bool) -> Void) {
        seeks.append(seconds)
        completions.append(completion)
    }

    var pendingSeeks: Int { completions.count }
    /// 古い順に、移動の終わりを届ける。
    func finishSeek(_ finished: Bool = true) {
        guard !completions.isEmpty else { return }
        currentTime = seeks[seeks.count - completions.count]
        completions.removeFirst()(finished)
    }
}

/// 再生中だけの監視を、始めた数と外した数で見る。
@MainActor final class FakeWatches {
    private final class Watch: PlaybackWatch {
        let onCancel: @MainActor () -> Void
        init(_ onCancel: @escaping @MainActor () -> Void) { self.onCancel = onCancel }
        func cancel() { onCancel() }
    }
    private(set) var active = 0
    func add() -> any PlaybackWatch {
        active += 1
        return Watch { self.active -= 1 }
    }
}

/// 開けるまで待つ所。
actor TestGate {
    private var isOpen: Bool
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(open: Bool = false) { isOpen = open }
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}

/// 条件が満たされるまで待つ（最大 5 秒）。
@MainActor func waitUntil(
    _ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    for _ in 0..<1_000 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("待ちきれなかった", sourceLocation: sourceLocation)
}
