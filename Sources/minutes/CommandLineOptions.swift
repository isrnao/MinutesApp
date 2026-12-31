import Foundation
import MinutesCore
import MinutesPipeline

/// `minutes run`・`minutes bench` の引数（依存を増やさないよう、自分で読む）。
struct RunOptions {
    var audio: JobSpec.Audio
    var title: String
    var meetingStart: Date?
    var names: [String: String] = [:]
    var learn = false
    var outputRoot: URL
    var dataDirectory: URL?
    var templateURL: URL?
    var modelRoot: URL?
    var json = false
    /// 議事録から外すラベル（`--exclude マイク側の話者1,マイク側の話者2`）。
    var excluded: Set<String> = []
    /// マイク側を文字起こしする（`--no-mic` で切る）。
    var includeMicrophone = true

    static let usage = """
        使い方:
          minutes run   (--audio <音声> | --app <x_相手側.wav> --mic <x_マイク.wav> [--mic-delay <秒> | --meta <x_録音情報.json>])
                        --out <出力フォルダ> [--title <会議名>] [--date <ISO 8601>] [--names 相手側の話者1=名前,...]
                        [--learn] [--data <データのフォルダ>] [--template <テンプレート>] [--json]
                        [--exclude マイク側の話者1,...]（議事録から外すラベル） [--no-mic]（マイク側を文字起こししない）
                        [--models <専用モデルフォルダ>]（Haas 1.5 はアプリ同梱、Metal・逐語、直列）
          minutes bench 同じ引数。議事録は作らず、段階ごとの時間とピークのメモリを出す
          minutes regenerate --transcript <確定済みの.txt> --out <出力フォルダ>
                             [--date <ISO 8601>] [--template <テンプレート>] [--models <専用モデルフォルダ>]
                             [--json]（保存先ではなく計測秒数を JSON で出力）
                             [--glossary <glossary.json>|none]（既定はアプリの用語集。none で使わない）
          minutes memwatch --pid <番号> [--interval <秒>]   ほかのプロセスの footprint の最大を外から測る
          minutes install-models <フォルダ>   検証して専用領域に初回取り込み
          minutes doctor [フォルダ]   単独動作用のモデル・同梱サーバー・標準テンプレートを検査（JSON）
          minutes verify-models [フォルダ]   モデルの検査
          minutes version

        --date が無ければ会議日は「不明」。--learn を付けたときだけ声を覚える。
        入力の音声は動かさない。出力は <出力フォルダ>/議事録/ に書く。
        """

    enum ParseError: Error, CustomStringConvertible {
        case missing(String)
        case invalid(String)

        var description: String {
            switch self {
            case .missing(let name): "\(name) が要ります。"
            case .invalid(let name): "\(name) の値が読めません。"
            }
        }
    }

    private static let valueKeys: Set<String> = [
        "--audio", "--app", "--mic", "--mic-delay", "--meta", "--out", "--title", "--date", "--names", "--data",
        "--template", "--exclude", "--models",
    ]

    static func parse(_ arguments: [String]) throws(ParseError) -> RunOptions {
        var values: [String: String] = [:]
        var flags: Set<String> = []
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            switch key {
            case "--learn", "--json", "--no-mic":
                flags.insert(key)
                index += 1
            default:
                guard valueKeys.contains(key), index + 1 < arguments.count else { throw .invalid(key) }
                values[key] = arguments[index + 1]
                index += 2
            }
        }
        func url(_ key: String) -> URL? {
            values[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        }

        let audio: JobSpec.Audio
        var title = values["--title"]
        var meetingStart: Date?
        if let single = url("--audio") {
            audio = .single(single)
            title = title ?? single.deletingPathExtension().lastPathComponent
        } else if let app = url("--app"), let mic = url("--mic") {
            var delay = 0.0
            if let meta = url("--meta") {
                guard let recording = RecordingMetadata(contentsOf: meta) else { throw .invalid("--meta") }
                delay = recording.micDelaySeconds
                title = title ?? recording.title
                meetingStart = recording.startedAt
            }
            if let text = values["--mic-delay"] {
                guard let value = Double(text), value.isFinite else { throw .invalid("--mic-delay") }
                delay = value
            }
            audio = .dual(app: app, mic: mic, micDelay: delay)
            // アプリの録音なら、末尾（前の版は `_app`）を外して会議名にする。
            title =
                title
                ?? String(app.deletingPathExtension().lastPathComponent.replacing(/_(?:相手側|app)$/, with: ""))
        } else {
            throw .missing("--audio か --app と --mic")
        }
        if let text = values["--date"] {
            guard let date = ISO8601DateFormatter().date(from: text) else { throw .invalid("--date") }
            meetingStart = date
        }
        guard let output = url("--out") else { throw .missing("--out") }
        var names: [String: String] = [:]
        if let text = values["--names"] {
            for pair in text.split(separator: ",") {
                let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { throw .invalid("--names") }
                names[SpeakerLabel.current(parts[0])] = parts[1]
            }
        }
        var options = RunOptions(
            audio: audio, title: title ?? "会議", meetingStart: meetingStart, names: names,
            learn: flags.contains("--learn"), outputRoot: output, dataDirectory: url("--data"),
            templateURL: url("--template"), json: flags.contains("--json"))
        if let text = values["--exclude"] {
            options.excluded = Set(text.split(separator: ",").map { SpeakerLabel.current(String($0)) })
        }
        options.modelRoot = url("--models")
        options.includeMicrophone = !flags.contains("--no-mic")
        return options
    }

}
