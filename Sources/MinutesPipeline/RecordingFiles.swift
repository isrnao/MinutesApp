import Foundation

/// 1 回の録音のファイル（録音中は作業用のフォルダに置き、議事録を作る前に `録音/` へ移す）。
package struct RecordingFiles: Sendable, Codable, Equatable {
    package var app: URL
    package var mic: URL
    package var mix: URL
    package var meta: URL
    /// キューへの保存まで置く目印。落ちたあとの起動で、これを手がかりに拾い直す。
    package var marker: URL

    /// 共通の名前の後ろに付くもの。
    struct Suffixes: Sendable, Equatable {
        let app, mic, mix, meta, marker: String

        static let current = Suffixes(
            app: "_相手側.wav", mic: "_マイク.wav", mix: "_ミックス.wav", meta: "_録音情報.json", marker: "_録音中.marker")
        /// 前の版が付けたもの。残っている録音を読むためだけに使う。
        static let former = Suffixes(
            app: "_app.wav", mic: "_mic.wav", mix: "_mix.wav", meta: "_meta.json", marker: "_recording.marker")
        /// 読むときに探す順。
        static let all = [current, former]
    }

    package init(directory: URL, name: String) {
        self.init(directory: directory, name: name, suffixes: .current)
    }

    init(directory: URL, name: String, suffixes: Suffixes) {
        app = directory.appendingPathComponent(name + suffixes.app)
        mic = directory.appendingPathComponent(name + suffixes.mic)
        mix = directory.appendingPathComponent(name + suffixes.mix)
        meta = directory.appendingPathComponent(name + suffixes.meta)
        marker = directory.appendingPathComponent(name + suffixes.marker)
    }

    /// 目印のファイル名から、その録音の名前とファイルを求める。前の版の録音なら、ファイルも前の版の名前になる。
    /// 目印でなければ nil。
    package static func marked(by file: String, in directory: URL) -> (name: String, files: RecordingFiles)? {
        for suffixes in Suffixes.all where file.hasSuffix(suffixes.marker) {
            let name = String(file.dropLast(suffixes.marker.count))
            return (name, RecordingFiles(directory: directory, name: name, suffixes: suffixes))
        }
        return nil
    }

    package var all: [URL] { [app, mic, mix, meta] }

    /// 目印は最後に消す。途中で落ちても、次の起動で拾い直せる。
    package func removeAll() {
        for url in all + [marker] { try? FileManager.default.removeItem(at: url) }
    }
}
