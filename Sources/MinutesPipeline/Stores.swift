import Foundation
import MinutesCore

package enum StoreError: Error, Sendable, Equatable {
    case writeFailed(String)
    /// `voices.json` が読めない。上書きして声を失わないよう、止める。
    case unreadableSpeakers
    /// `glossary.json` が読めない。上書きして一覧を失わないよう、画面では保存を止める。
    case unreadableGlossary
}

/// ファイルを、持ち主だけが読める形で、一時ファイルから置き換えて書く。
package enum SecureFile {
    package static func write(_ data: Data, to url: URL) throws(StoreError) {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw .writeFailed(url.lastPathComponent)
        }
    }
}

/// 出力のフォルダ（`議事録/`・`録音/`）。
package struct OutputFolder: Sendable {
    package let root: URL

    package init(root: URL) {
        self.root = root
    }

    /// 議事録と文字起こし。
    package var minutesDirectory: URL { root.appendingPathComponent("議事録", isDirectory: true) }
    package var recordingsDirectory: URL { root.appendingPathComponent("録音", isDirectory: true) }

    /// 読むときに探す順。後ろは前の版が使ったフォルダで、新しい会議は入れない。
    var minutesDirectories: [URL] {
        [minutesDirectory, root.appendingPathComponent("protocols", isDirectory: true)]
    }
    var recordingsDirectories: [URL] {
        [recordingsDirectory, root.appendingPathComponent("recordings", isDirectory: true)]
    }

    /// ファイルの選択画面で最初に開くフォルダ。更新した後、新しい会議をまだ保存していなければ、前の版のフォルダ。
    package var minutesDirectoryToBrowse: URL {
        minutesDirectories.first { FileManager.default.fileExists(atPath: $0.path) } ?? minutesDirectory
    }

    package func transcriptURL(_ name: String) -> URL { directory(of: name).appendingPathComponent(name + ".txt") }
    package func minutesURL(_ name: String) -> URL { directory(of: name).appendingPathComponent(name + ".md") }

    /// 会議の議事録と文字起こしを置くフォルダ。前の版が書き始めた会議は、2 つのフォルダに分かれないよう、そこに書き続ける。
    private func directory(of name: String) -> URL {
        minutesDirectories.first { directory in
            [".txt", ".md"].contains {
                FileManager.default.fileExists(atPath: directory.appendingPathComponent(name + $0).path)
            }
        } ?? minutesDirectory
    }

    /// 保存先への書き込みと、履歴からの片付け（`MeetingTrash`）を、アプリとコマンド版を通して重ねない。
    /// 利用者のフォルダに余計なファイルを増やさないよう、フォルダそのものをロックする。使用中なら nil。
    func lease() throws -> FileLease? {
        try FileLease(at: root.resolvingSymlinksInPath(), create: false, readOnly: true)
    }

    /// 片付けの側がロックを持つのは一瞬なので、少しだけ待つ。取れなくても、処理の結果を失わないよう書き込みは進める
    /// （片付けの側は、移す直前にファイルが変わっていないかを確かめる）。
    private func exclusively<T>(_ body: () throws(StoreError) -> T) throws(StoreError) -> T {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let deadline = ContinuousClock.now + Tuning.outputLockWait
        var lease: FileLease?
        repeat {
            do { lease = try self.lease() } catch { break }
            if lease == nil { usleep(20_000) }
        } while lease == nil && ContinuousClock.now < deadline
        defer { withExtendedLifetime(lease) {} }
        return try body()
    }

    @discardableResult
    package func saveTranscript(_ text: String, name: String) throws(StoreError) -> URL {
        let url = transcriptURL(name)
        try exclusively { () throws(StoreError) in try SecureFile.write(Data(text.utf8), to: url) }
        return url
    }

    /// 議事録に付ける、文字起こしの全文の見出し。
    static let transcriptHeading = "## 文字起こし全文"
    /// 前の版の見出し。読むだけ。
    static let formerTranscriptHeading = "## Full Transcript"
    /// 議事録の本文と、後ろに付ける文字起こしの全文との区切り。
    package static let transcriptSeparator = "\n\n---\n\n\(transcriptHeading)\n\n"
    static let formerTranscriptSeparator = "\n\n---\n\n\(formerTranscriptHeading)\n\n"

    /// 議事録のファイルの中の区切りの場所。前の版の議事録でも探す。
    package static func transcriptSeparator(in text: String) -> Range<String.Index>? {
        text.range(of: transcriptSeparator) ?? text.range(of: formerTranscriptSeparator)
    }

    /// 議事録の後ろに、文字起こしの全文を付けて書く。
    @discardableResult
    package func saveMinutes(_ minutes: String, transcript: String, name: String, replace: Bool = true)
        throws(StoreError) -> URL
    {
        let url = minutesURL(name)
        let data = Data((minutes + Self.transcriptSeparator + transcript).utf8)
        return try exclusively { () throws(StoreError) in
            if replace {
                try SecureFile.write(data, to: url)
            } else {
                let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: temporary) }
                try SecureFile.write(data, to: temporary)
                do {
                    try FileManager.default.moveItem(at: temporary, to: url)
                } catch {
                    throw .writeFailed(url.lastPathComponent)
                }
            }
            return url
        }
    }

    /// 録音を `録音/` へ移す（アプリが録ったものだけ。コマンド版は入力のファイルを動かさない）。
    package func moveRecording(_ source: URL, as fileName: String) throws(StoreError) -> URL {
        let destination = recordingsDirectory.appendingPathComponent(fileName)
        return try exclusively { () throws(StoreError) in
            do {
                try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: source, to: destination)
            } catch {
                throw .writeFailed(fileName)
            }
            return destination
        }
    }

    /// 会議名が決まったときに、文字起こしと移し終えた録音の名前を付け直す。
    /// 1 つでも変えられなければ全部を元に戻して false（同じ会議のファイルの名前をそろえておく）。
    package func rename(_ old: String, to new: String, title: String, recordings: RecordingFiles?) -> Bool {
        (try? exclusively { () throws(StoreError) in
            renameFiles(old, to: new, title: title, recordings: recordings)
        }) ?? false
    }

    private func renameFiles(_ old: String, to new: String, title: String, recordings: RecordingFiles?) -> Bool {
        let fileManager = FileManager.default
        let transcript = transcriptURL(old)
        var moves = [
            (from: transcript, to: transcript.deletingLastPathComponent().appendingPathComponent(new + ".txt"))
        ]
        var meta: URL?
        for source in recordings?.all ?? [] {
            let file = source.lastPathComponent
            guard let kind = file.lastIndex(of: "_"),
                let directory = recordingsDirectories.first(where: {
                    fileManager.fileExists(atPath: $0.appendingPathComponent(file).path)
                })
            else { continue }
            let destination = directory.appendingPathComponent(new + file[kind...])
            moves.append((directory.appendingPathComponent(file), destination))
            if source == recordings?.meta { meta = destination }
        }
        if !fileManager.fileExists(atPath: transcript.path) { moves.removeFirst() }
        for (index, move) in moves.enumerated() {
            do {
                try fileManager.moveItem(at: move.from, to: move.to)
            } catch {
                for done in moves[..<index].reversed() { try? fileManager.moveItem(at: done.to, to: done.from) }
                return false
            }
        }
        // 説明の中の名前も合わせる。書けなくても、録音は読める。
        if let meta, let saved = RecordingMetadata(contentsOf: meta) {
            let files = moves.map(\.to.lastPathComponent).filter { !$0.hasSuffix(".txt") }
            try? saved.renamed(title: title, files: files).write(to: meta)
        }
        return true
    }
}

/// 名前を付けた人の声（`voices.json`）。読み書きを 1 か所にまとめ、確定が重なっても壊さない。
package actor VoiceStore {
    private let url: URL

    package init(url: URL) {
        self.url = url
    }

    /// 無ければ空。あるのに読めなければ失敗（上書きして声を失わないため）。
    package func load() throws(StoreError) -> [KnownVoice] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            return try [KnownVoice].decodeSpeakersFile(Data(contentsOf: url))
        } catch {
            throw .unreadableSpeakers
        }
    }

    package func save(_ speakers: [KnownVoice]) throws(StoreError) {
        let data: Data
        do {
            data = try speakers.encodedSpeakersFile()
        } catch {
            throw .writeFailed(url.lastPathComponent)
        }
        try SecureFile.write(data, to: url)
    }

    package enum Edit: Sendable {
        case add(String)
        case rename(Int, String)
        case forgetVoice(Int)
        case delete(Int)
    }

    package enum EditError: LocalizedError {
        case invalidName, duplicate, changed, busy

        package var errorDescription: String? {
            switch self {
            case .invalidName: "名前を1行で入力してください。"
            case .duplicate: "この名前はすでに登録されています。"
            case .changed: "登録内容が変わりました。一覧を再読み込みしてください。"
            case .busy: "話者の記録を開けません。少し待ってからやり直してください。"
            }
        }
    }

    /// 名前が識別子を兼ねるため、表示時と同じ一覧に対してだけ変更する。
    package func edit(_ edit: Edit, snapshot: [KnownVoice]) throws -> [KnownVoice] {
        guard let lease = try? FileLease(at: url.appendingPathExtension("lock"), create: true) else {
            throw EditError.busy
        }
        defer { withExtendedLifetime(lease) {} }
        var current = try load()
        guard current == snapshot else { throw EditError.changed }

        func checked(_ input: String, excluding index: Int? = nil) throws -> String {
            let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
                throw EditError.invalidName
            }
            guard !current.indices.contains(where: { $0 != index && current[$0].name == name }) else {
                throw EditError.duplicate
            }
            return name
        }

        switch edit {
        case .add(let input):
            let name = try checked(input)
            current.append(KnownVoice(name: name))
        case .rename(let index, let input):
            guard current.indices.contains(index) else { throw EditError.changed }
            let name = try checked(input, excluding: index)
            current[index].name = name
        case .forgetVoice(let index):
            guard current.indices.contains(index) else { throw EditError.changed }
            current[index].forget()
        case .delete(let index):
            guard current.indices.contains(index) else { throw EditError.changed }
            current.remove(at: index)
        }
        try save(current)
        return current
    }

    /// 確定した名前で声を覚える。
    package func learn(
        jobID: UUID,
        mapping: [String: String],
        embeddings: [String: [Float]],
        speakingTimes: [String: Double],
        excludedLabels: Set<String>,
        now: Date
    ) throws(StoreError) -> VoiceMemory.Outcome {
        // 別プロセスの確定も含め、読込から保存までを排他する。
        guard let lease = try? FileLease(at: url.appendingPathExtension("lock"), create: true) else {
            throw .writeFailed(url.lastPathComponent)
        }
        defer { withExtendedLifetime(lease) {} }
        let stored = try load()
        let applied = Set(stored.filter { $0.learningJobIDs.contains(jobID) }.map(\.name))
        var outcome = VoiceMemory.update(
            stored, mapping: mapping.filter { !applied.contains($0.value) }, embeddings: embeddings,
            speakingTimes: speakingTimes, excludedLabels: excludedLabels, now: now)
        if !outcome.learned.isEmpty {
            let learned = Set(outcome.learned)
            for index in outcome.speakers.indices where learned.contains(outcome.speakers[index].name) {
                var ids = outcome.speakers[index].learningJobIDs
                ids.append(jobID)
                outcome.speakers[index].learningJobIDs = Array(ids.suffix(JobQueue.keptFinishedJobs))
            }
            try save(outcome.speakers)
        }
        return outcome
    }
}

/// 段階ごとの時間の記録（`processing_times.jsonl`）。本文や名前は入れない。
package actor ProcessingTimeLog {
    package struct Entry: Sendable, Codable, Equatable {
        package var ts: String
        package var jobID: String
        package var stage: String
        package var wallClockSeconds: Double
        package var audioSeconds: Double
        package var engine: String
        package var diarizerMode: String
        package var peakFootprintBytes: UInt64?
        package var workerPeakBytes: UInt64? = nil
        package var detailSeconds: [String: Double]? = nil
    }

    private let url: URL

    package init(url: URL) {
        self.url = url
    }

    /// 記録を読む（進み具合の見込みの補正に使う）。読めない行は飛ばす。新しい `limit` 行だけを読む。
    package nonisolated static func read(_ url: URL, limit: Int = 400) -> [Entry] {
        guard limit > 0, let file = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? file.close() }
        // 常駐中に増え続けるログは末尾から読む。ブロックの境界で切れた行は前のブロックとつなぐ。
        do {
            let decoder = JSONDecoder()
            var offset = try file.seekToEnd()
            var remaining = limit
            var result: [Entry] = []
            var fragment = Data()
            while offset > 0, remaining > 0 {
                let size = Int(min(offset, 64 * 1024))
                offset -= UInt64(size)
                try file.seek(toOffset: offset)
                guard var data = try file.read(upToCount: size), data.count == size else { break }
                data.append(fragment)
                let lines = data.split(separator: 10, omittingEmptySubsequences: false)
                fragment = offset > 0 ? Data(lines[0]) : Data()
                for line in lines.dropFirst(offset > 0 ? 1 : 0).reversed() where !line.isEmpty {
                    if let entry = try? decoder.decode(Entry.self, from: line) { result.append(entry) }
                    remaining -= 1
                    if remaining == 0 { break }
                }
            }
            return result.reversed()
        } catch { return [] }
    }

    /// 進み具合の見込みの補正に使う形にする。エコー除去は文字起こしの段階に含める（画面では同じ段階）。
    /// 議事録の記録は音声の長さを持たないので、同じジョブの文字起こしの記録から取る。
    package nonisolated static func samples(_ entries: [Entry]) -> [ProcessingEstimator.Sample] {
        var audio: [String: Double] = [:]
        var echo: [String: Double] = [:]
        var samples: [ProcessingEstimator.Sample] = []
        for entry in entries {
            if entry.stage == EchoReport.stageName {
                echo[entry.jobID, default: 0] += entry.wallClockSeconds
                continue
            }
            switch JobStage(saved: entry.stage) {
            case .transcribing:
                audio[entry.jobID] = entry.audioSeconds
                samples.append(
                    .init(
                        stage: .transcribing, audioSeconds: entry.audioSeconds,
                        seconds: entry.wallClockSeconds + (echo[entry.jobID] ?? 0)))
            case .diarizing:
                samples.append(
                    .init(stage: .diarizing, audioSeconds: entry.audioSeconds, seconds: entry.wallClockSeconds))
            case .generatingMinutes:
                guard let seconds = audio[entry.jobID] else { continue }
                samples.append(
                    .init(stage: .generatingMinutes, audioSeconds: seconds, seconds: entry.wallClockSeconds))
            case nil: continue
            }
        }
        return samples
    }

    package func append(_ entry: Entry) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let line = try? encoder.encode(entry) else { return }
        let fileManager = FileManager.default
        do {
            if !fileManager.fileExists(atPath: url.path) {
                try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                fileManager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line + Data("\n".utf8))
        } catch {
            // 記録が書けなくても、議事録の処理は止めない。
        }
    }
}

/// 用語集（`glossary.json`）。アプリの画面で編集し、議事録を作るたびに読み直す（編集が次の議事録から効く）。
package actor GlossaryStore {
    private struct File: Codable {
        var schemaVersion: Int
        var entries: [GlossaryEntry]
    }

    private let url: URL

    package init(url: URL) {
        self.url = url
    }

    /// 無ければ空。あるのに読めなければ失敗（画面から上書きしないため）。
    package func load() throws(StoreError) -> [GlossaryEntry] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data),
            file.schemaVersion == 1
        else { throw .unreadableGlossary }
        return file.entries
    }

    /// 一覧を開いてから別の登録があれば、その内容を古い一覧で消さない。
    package func save(_ entries: [GlossaryEntry], ifUnchangedFrom original: [GlossaryEntry]) throws(StoreError) -> Bool
    {
        guard try load() == original else { return false }
        try save(entries)
        return true
    }

    package func save(_ entries: [GlossaryEntry]) throws(StoreError) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(File(schemaVersion: 1, entries: entries)) else {
            throw .writeFailed(url.lastPathComponent)
        }
        try SecureFile.write(data, to: url)
    }
}
