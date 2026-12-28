import Foundation

/// 2 本の録音の横に置く説明（`<名前>_meta.json`）。前の版の録音も読めるよう、項目名と日付の形（ISO 8601）を変えない。
/// 会議名に人名が入りうるので、ログには出さない。
package struct RecordingMetadata: Sendable, Codable, Equatable {
    package static let fileSuffix = "_meta.json"

    private var version = 2
    package private(set) var title: String
    package let appName: String
    package let startedAt: Date
    package let stoppedAt: Date
    /// マイク − 相手側（秒）。
    package let micDelaySeconds: Double
    package private(set) var files: [String]?

    package init(
        title: String, appName: String, startedAt: Date, stoppedAt: Date, micDelaySeconds: Double, files: RecordingFiles
    ) {
        (self.title, self.appName) = (title, appName)
        (self.startedAt, self.stoppedAt) = (startedAt, stoppedAt)
        self.micDelaySeconds = micDelaySeconds
        self.files = files.all.map(\.lastPathComponent)
    }

    /// 会議名が決まり、ファイルの名前を付け直したとき。
    package func renamed(title: String, files: [String]) -> Self {
        var copy = self
        (copy.title, copy.files) = (title, files)
        return copy
    }

    /// 無いか壊れていれば nil。
    package init?(contentsOf url: URL) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let saved = try? decoder.decode(Self.self, from: Data(contentsOf: url)) else { return nil }
        self = saved
    }

    package func write(to url: URL) throws(StoreError) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let json = try? encoder.encode(self) else { throw .writeFailed(url.lastPathComponent) }
        try SecureFile.write(json, to: url)
    }
}
