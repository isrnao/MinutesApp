import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

/// 前の版が保存したフォルダとファイルを、そのまま読み、片付け、書き続けられるか。
@Suite struct FormerFilesTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "minutes-former-\(UUID().uuidString)")
    private let start = Date(timeIntervalSince1970: 1_798_419_600)
    private var output: OutputFolder { OutputFolder(root: root) }
    private var library: MeetingLibrary { MeetingLibrary(root: root) }
    private var documents: URL { root.appendingPathComponent("protocols") }
    private var recordings: URL { root.appendingPathComponent("recordings") }

    private func remove() { try? FileManager.default.removeItem(at: root) }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// 前の版が保存した形で、架空の会議を置く。
    private func add(_ title: String, documentsOnly: Bool = false) throws -> String {
        let name = OutputNaming.basename(title: title, start: start, id: UUID())
        for folder in [documents, recordings] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let transcript = "[00:00] SPEAKER_0: はい"
        try Data(transcript.utf8).write(to: documents.appendingPathComponent(name + ".txt"))
        try Data(("# \(title)\n\n---\n\n## Full Transcript\n\n" + transcript).utf8)
            .write(to: documents.appendingPathComponent(name + ".md"))
        guard !documentsOnly else { return name }
        let files = RecordingFiles(directory: recordings, name: name, suffixes: .former)
        for url in [files.app, files.mic, files.mix] { try Data(count: 100).write(to: url) }
        try RecordingMetadata(
            title: title, appName: "架空", startedAt: start, stoppedAt: start, micDelaySeconds: 0.5, files: files
        ).write(to: files.meta)
        return name
    }

    @Test func historyShowsFormerAndNewMeetingsTogether() throws {
        defer { remove() }
        let former = try add("前の定例")
        let new = OutputNaming.basename(title: "新しい定例", start: start, id: UUID())
        try output.saveMinutes("# 新しい定例", transcript: "[00:00] 話者1: はい", name: new)
        let snapshot = try library.scan()
        #expect(Set(snapshot.meetings.map(\.id.name)) == [former, new])
        #expect(snapshot.unrecognized == 0)
        let meeting = try #require(snapshot.meetings.first { $0.id.name == former })
        #expect(meeting.files.count == MeetingFileKind.allCases.count)
        #expect(meeting.title == "前の定例")
        #expect(meeting.micDelaySeconds == 0.5)
        #expect(meeting == library.meeting(named: former))
        let document = try #require(meeting.document).url
        #expect(MeetingLibrary.location(of: document)?.name == former)
        #expect(library.meeting(named: new)?.document?.url.deletingLastPathComponent().lastPathComponent == "議事録")
    }

    @Test(arguments: [true, false])
    func formerMeetingMovesToTheTrash(documentsOnly: Bool) throws {
        defer { remove() }
        let name = try add("前の定例", documentsOnly: documentsOnly)
        // 議事録だけの会議は、本文の区切りでこのアプリの出力だと確かめる。
        if documentsOnly { try FileManager.default.removeItem(at: documents.appendingPathComponent(name + ".txt")) }
        let trash = MeetingTrash(library: library) { try FileManager.default.removeItem(at: $0) }
        let plan = try trash.plan(.meeting, name: name)
        #expect(plan.files.count == (documentsOnly ? 1 : 6))
        #expect(trash.execute(plan).failure == nil)
        #expect(try library.scan().total.files == 0)
    }

    @Test func correctionKeepsTheFormerTranscript() async throws {
        defer { remove() }
        let url = documents.appendingPathComponent(try add("前の定例") + ".md")
        let original = try await MinutesCorrection.open(url)
        #expect(original.body == "# 前の定例")
        let selection = try #require(original.selection(NSRange(location: 2, length: 2)))
        _ = try await original.replacing(selection, with: "次の")
        #expect(
            try String(contentsOf: url, encoding: .utf8)
                == "# 次の定例\n\n---\n\n## Full Transcript\n\n[00:00] SPEAKER_0: はい")
    }

    /// 名前の確認を待つ間にアプリを更新しても、1 つの会議のファイルが 2 つのフォルダに分かれない。
    @Test func meetingStartedByTheFormerVersionStaysInItsFolder() throws {
        defer { remove() }
        let name = try add("会議")
        let renamed = OutputNaming.basename(title: "納期の確認", start: start, id: UUID())
        let staged = RecordingFiles(
            directory: root.appendingPathComponent("staging"), name: name, suffixes: .former)
        #expect(output.rename(name, to: renamed, title: "納期の確認", recordings: staged))
        #expect(output.transcriptURL(renamed) == documents.appendingPathComponent(renamed + ".txt"))
        try output.saveMinutes("# 納期の確認", transcript: "本文", name: renamed)
        #expect(exists(documents.appendingPathComponent(renamed + ".md")))
        #expect(!exists(output.minutesDirectory))
        let moved = RecordingFiles(directory: recordings, name: renamed, suffixes: .former)
        #expect(moved.all.allSatisfy(exists))
        let metadata = try #require(RecordingMetadata(contentsOf: moved.meta))
        #expect(metadata.title == "納期の確認")
        #expect(metadata.files == moved.all.map(\.lastPathComponent))
        // 新しい会議は、前のフォルダに入れない。
        #expect(output.minutesURL("別の会議").deletingLastPathComponent() == output.minutesDirectory)
    }

    /// 更新した直後は「議事録」フォルダがまだ無い。選択画面を、前の版の会議がある所から始める。
    @Test func fileSelectionStartsWhereTheMeetingsAre() throws {
        defer { remove() }
        #expect(output.minutesDirectoryToBrowse == output.minutesDirectory)
        _ = try add("前の定例")
        #expect(output.minutesDirectoryToBrowse.lastPathComponent == "protocols")
        try output.saveMinutes("# 新しい定例", transcript: "本文", name: "新しい定例")
        #expect(output.minutesDirectoryToBrowse == output.minutesDirectory)
    }

    @Test func markerTellsTheVersionOfTheRecording() throws {
        for suffixes in RecordingFiles.Suffixes.all {
            let files = RecordingFiles(directory: root, name: "定例_1", suffixes: suffixes)
            let found = try #require(RecordingFiles.marked(by: files.marker.lastPathComponent, in: root))
            #expect(found.name == "定例_1")
            #expect(found.files == files)
        }
        #expect(RecordingFiles.marked(by: "定例_相手側.wav", in: root) == nil)
    }

    /// 名前の確認を待っている会議を、前の版の保存した形から開く。
    @Test func waitingMeetingOpensWithTheNewNames() throws {
        let label = SpeakerKey(side: .remote, id: SpeakerLabel.numbered(0)).encoded
        let files = RecordingFiles(directory: root, name: "定例", suffixes: .former)
        let job = AnalyzedJob(
            spec: JobSpec(
                title: "定例", meetingStart: start, enqueuedAt: start,
                audio: .dual(app: files.app, mic: files.mic, micDelay: 0), recordings: files),
            name: "定例", viability: .bothSides, echo: .notMeasured,
            segments: [TranscriptSegment(start: 0, end: 1, text: "はい", speaker: SpeakerLabel.otherSide)],
            plan: .bothSides(
                remote: Diarization(turns: [.init(start: 0, end: 1, speaker: "話者1")], speakingTimes: ["話者1": 1]),
                local: Diarization(turns: [])),
            naming: NamingRequest(
                jobID: UUID(), labels: [label],
                matches: [label: .init(assignedName: label, topCandidates: [], isMatched: false)],
                speakingTimes: [label: 1]),
            warnings: [], stageSeconds: [:], transcriptPath: "/tmp/架空.txt")
        var json = String(decoding: try JSONEncoder().encode(job), as: UTF8.self)
        #expect(json.contains("\"dualTrack\""))
        for (new, former) in [
            ("相手側の話者1", "R_SPEAKER_0"), ("話者1", "SPEAKER_0"), ("\"bothSides\"", "\"both\""),
        ] {
            #expect(json.contains(new))
            json = json.replacing(new, with: former)
        }
        #expect(try JSONDecoder().decode(AnalyzedJob.self, from: Data(json.utf8)) == job)
    }
}
