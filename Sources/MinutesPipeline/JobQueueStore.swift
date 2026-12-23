import CryptoKit
import Foundation
import MinutesCore

/// キューの保存形式、読み書き、旧形式からの移行。状態遷移は JobQueue が担当する。
struct JobQueueStore {
    typealias Entry = JobQueue.Entry
    let fileURL: URL

    /// 完了後にファイルへ残す項目を限定する。自由記述・タイトル・パスは保存しない。
    struct History: Codable, Equatable {
        enum Status: String, Codable { case done, failed }
        enum Warning: String, Codable { case generationFailed, other }

        let id: UUID
        let enqueuedAt: Date
        let status: Status
        let warning: Warning?
        let processingSeconds: Double?
        let fingerprint: Data

        init(_ entry: Entry) throws {
            id = entry.spec.id
            enqueuedAt = entry.spec.enqueuedAt
            status = entry.state == .done ? .done : .failed
            let warnings = entry.report?.warnings ?? []
            warning =
                warnings.contains(JobRunner.minutesFailedWarning)
                ? .generationFailed : (warnings.isEmpty ? nil : .other)
            processingSeconds = entry.report?.stages["processingElapsed"]
            fingerprint = try Self.fingerprint(entry.spec)
        }

        /// 同じ ID で別の録音が渡された場合に、誤って目印を消さないための照合値。
        static func fingerprint(_ spec: JobSpec) throws -> Data {
            struct Input: Encodable {
                var id: UUID
                var audio: JobSpec.Audio
                var recordings: RecordingFiles?
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(Input(id: spec.id, audio: spec.audio, recordings: spec.recordings))
            return Data(SHA256.hash(data: data))
        }
    }

    private struct Snapshot: Codable, Equatable {
        var schemaVersion: Int
        var jobs: [Entry]
        var history: [History]?

        var isSupported: Bool {
            let ids = jobs.map { $0.spec.id } + (history ?? []).map(\.id)
            guard Set(ids).count == ids.count else { return false }
            switch schemaVersion {
            case 1: return history == nil
            case JobQueue.schemaVersion:
                guard let history, history.allSatisfy({ $0.fingerprint.count == 32 }) else { return false }
                return !jobs.contains { $0.state.isTerminal }
            default: return false
            }
        }
    }

    func load() throws -> (jobs: [Entry], history: [History], migrating: Bool) {
        let data: Data
        do { data = try Data(contentsOf: fileURL) } catch CocoaError.fileReadNoSuchFile { return ([], [], false) }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard snapshot.isSupported else { throw CocoaError(.fileReadCorruptFile) }
        let history = try snapshot.history ?? snapshot.jobs.filter(\.state.isTerminal).map(History.init)
        return (
            snapshot.jobs.filter { !$0.state.isTerminal }, Array(history.suffix(JobQueue.keptFinishedJobs)),
            snapshot.schemaVersion == 1
        )
    }

    func save(_ entries: [Entry], history: [History], verifyMigration: Bool) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let snapshot = Snapshot(
            schemaVersion: JobQueue.schemaVersion,
            jobs: entries.filter { !$0.state.isTerminal }, history: history)
        let data = try encoder.encode(snapshot)
        if verifyMigration {
            // 旧版からの移行時は別ファイルで往復を確認してから、元の一覧を置き換える。
            let candidate = fileURL.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: candidate) }
            try SecureFile.write(data, to: candidate)
            let check = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: candidate))
            guard check.isSupported, check == snapshot else { throw CocoaError(.fileReadCorruptFile) }
        }
        try SecureFile.write(data, to: fileURL)
    }
}
