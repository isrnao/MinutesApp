import Foundation

/// 1 回の録音のファイル（録音中は作業用のフォルダに置き、議事録を作る前に `recordings/` へ移す）。
package struct RecordingFiles: Sendable, Codable, Equatable {
    package var app: URL
    package var mic: URL
    package var mix: URL
    package var meta: URL
    /// キューへの保存まで置く目印。落ちたあとの起動で、これを手がかりに拾い直す。
    package var marker: URL

    package init(directory: URL, name: String) {
        app = directory.appendingPathComponent(name + "_app.wav")
        mic = directory.appendingPathComponent(name + "_mic.wav")
        mix = directory.appendingPathComponent(name + "_mix.wav")
        meta = directory.appendingPathComponent(name + RecordingMetadata.fileSuffix)
        marker = directory.appendingPathComponent(name + "_recording.marker")
    }

    package var all: [URL] { [app, mic, mix, meta] }

    /// 目印は最後に消す。途中で落ちても、次の起動で拾い直せる。
    package func removeAll() {
        for url in all + [marker] { try? FileManager.default.removeItem(at: url) }
    }
}
