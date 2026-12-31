import Foundation
import MinutesCore
import MinutesPipeline

enum ArgumentError: Error, CustomStringConvertible {
    case missing(String)
    case invalid(String)
    case unknown(String)

    var description: String {
        switch self {
        case .missing(let name): "\(name) が要ります。"
        case .invalid(let name): "\(name) の値が読めません。"
        case .unknown(let name): "\(name) という指定はありません。"
        }
    }
}

/// `--名前 値` と `--名前` の並び（依存を増やさないよう、自分で読む）。
/// 値の書き忘れで次の指定を値にしたり、二度書いた片方を黙って捨てたりしないよう、どちらも断る。
struct CommandArguments {
    private var values: [String: String] = [:]
    private var flags: Set<String> = []

    init(_ arguments: [String], keys: Set<String>, flags known: Set<String>) throws(ArgumentError) {
        var remaining = arguments[...]
        while let key = remaining.popFirst() {
            if known.contains(key) {
                flags.insert(key)
                continue
            }
            guard keys.contains(key) else { throw .unknown(key) }
            guard values[key] == nil, let value = remaining.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                throw .invalid(key)
            }
            values[key] = value
        }
    }

    subscript(_ key: String) -> String? { values[key] }

    func has(_ flag: String) -> Bool { flags.contains(flag) }

    func url(_ key: String) -> URL? {
        values[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    }

    func required(_ key: String) throws(ArgumentError) -> URL {
        guard let url = url(key) else { throw .missing(key) }
        return url
    }

    func date(_ key: String) throws(ArgumentError) -> Date? {
        guard let text = values[key] else { return nil }
        guard let date = ISO8601DateFormatter().date(from: text) else { throw .invalid(key) }
        return date
    }
}

/// `minutes run`・`minutes bench` の引数。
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
          minutes install-models <フォルダ>   検証して専用領域に初回取り込み
          minutes doctor [フォルダ]   単独動作用のモデル・同梱サーバー・標準テンプレートを検査（JSON）
          minutes verify-models [フォルダ]   モデルの検査
          minutes version

        --date が無ければ会議日は「不明」。--learn を付けたときだけ声を覚える。
        入力の音声は動かさない。出力は <出力フォルダ>/議事録/ に書く。
        """

    private static let valueKeys: Set<String> = [
        "--audio", "--app", "--mic", "--mic-delay", "--meta", "--out", "--title", "--date", "--names", "--data",
        "--template", "--exclude", "--models",
    ]

    static func parse(_ arguments: [String]) throws(ArgumentError) -> RunOptions {
        let values = try CommandArguments(arguments, keys: valueKeys, flags: ["--learn", "--json", "--no-mic"])

        let audio: JobSpec.Audio
        var title = values["--title"]
        var meetingStart: Date?
        if let single = values.url("--audio") {
            audio = .single(single)
            title = title ?? single.deletingPathExtension().lastPathComponent
        } else if let app = values.url("--app"), let mic = values.url("--mic") {
            var delay = 0.0
            if let meta = values.url("--meta") {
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
        meetingStart = try values.date("--date") ?? meetingStart
        let output = try values.required("--out")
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
            learn: values.has("--learn"), outputRoot: output, dataDirectory: values.url("--data"),
            templateURL: values.url("--template"), json: values.has("--json"))
        if let text = values["--exclude"] {
            options.excluded = Set(text.split(separator: ",").map { SpeakerLabel.current(String($0)) })
        }
        options.modelRoot = values.url("--models")
        options.includeMicrophone = !values.has("--no-mic")
        return options
    }
}
