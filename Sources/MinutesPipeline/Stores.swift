import Foundation
import MinutesCore

package enum StoreError: Error, Sendable, Equatable {
    case writeFailed(String)
    /// `speakers.json` が読めない。上書きして声を失わないよう、止める。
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

/// 出力のフォルダ（`protocols/`・`recordings/`）。
package struct OutputFolder: Sendable {
    package let root: URL

    package init(root: URL) {
        self.root = root
    }

    package var protocolsDirectory: URL { root.appendingPathComponent("protocols", isDirectory: true) }
    package var recordingsDirectory: URL { root.appendingPathComponent("recordings", isDirectory: true) }

    package func transcriptURL(_ name: String) -> URL { protocolsDirectory.appendingPathComponent(name + ".txt") }
    package func minutesURL(_ name: String) -> URL { protocolsDirectory.appendingPathComponent(name + ".md") }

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

    package static let transcriptSeparator = "\n\n---\n\n## Full Transcript\n\n"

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
                let temporary = protocolsDirectory.appendingPathComponent(".\(UUID().uuidString).tmp")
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

    /// 録音を `recordings/` へ移す（アプリが録ったものだけ。コマンド版は入力のファイルを動かさない）。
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
        var moves = [(from: transcriptURL(old), to: transcriptURL(new))]
        var meta: URL?
        for source in recordings?.all ?? [] {
            let file = source.lastPathComponent
            guard let kind = file.lastIndex(of: "_") else { continue }
            let destination = recordingsDirectory.appendingPathComponent(new + file[kind...])
            moves.append((recordingsDirectory.appendingPathComponent(file), destination))
            if source == recordings?.meta { meta = destination }
        }
        moves.removeAll { !fileManager.fileExists(atPath: $0.from.path) }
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

/// 名前を付けた人の声（`speakers.json`）。読み書きを 1 か所にまとめ、確定が重なっても壊さない。
package actor SpeakerStore {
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

/// 段階ごとの時間の記録（`stage_timing.jsonl`）。本文や名前は入れない。
package actor StageTimingLog {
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
            switch entry.stage {
            case EchoReport.stageName:
                echo[entry.jobID, default: 0] += entry.wallClockSeconds
            case JobStage.transcribing.rawValue:
                audio[entry.jobID] = entry.audioSeconds
                samples.append(
                    .init(
                        stage: .transcribing, audioSeconds: entry.audioSeconds,
                        seconds: entry.wallClockSeconds + (echo[entry.jobID] ?? 0)))
            case JobStage.diarizing.rawValue:
                samples.append(
                    .init(stage: .diarizing, audioSeconds: entry.audioSeconds, seconds: entry.wallClockSeconds))
            case JobStage.generatingProtocol.rawValue:
                guard let seconds = audio[entry.jobID] else { continue }
                samples.append(
                    .init(stage: .generatingProtocol, audioSeconds: seconds, seconds: entry.wallClockSeconds))
            default:
                continue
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
