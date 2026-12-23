import Foundation
import MinutesCore
import MinutesPipeline
import MinutesRuntime

func regenerate(_ arguments: [String]) async {
    let keys: Set<String> = [
        "--transcript", "--out", "--date", "--template", "--models", "--glossary",
    ]
    var values: [String: String] = [:]
    let json = arguments.contains("--json")
    var remaining = arguments.filter { $0 != "--json" }[...]
    while let key = remaining.popFirst() {
        guard keys.contains(key), values[key] == nil, let value = remaining.popFirst(), !value.isEmpty,
            !value.hasPrefix("--")
        else { fail(RunOptions.usage, code: 64) }
        values[key] = value
    }
    func url(_ key: String) -> URL? {
        values[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    }
    guard let transcript = url("--transcript"), let output = url("--out") else { fail(RunOptions.usage, code: 64) }
    var start: Date?
    if let date = values["--date"] {
        guard let parsed = ISO8601DateFormatter().date(from: date) else { fail("会議日の形式を確認してください", code: 64) }
        start = parsed
    }
    let pack = url("--models").map { ModelPack(root: $0) } ?? .installed
    var config = PipelineConfiguration(pack: pack, outputRoot: output)
    if let template = url("--template") { config.templateURL = template }
    // 指定が無ければアプリの用語集を使う。評価では none か専用のファイルを指定する。
    var glossary: [GlossaryEntry] = []
    if values["--glossary"] != "none" {
        if let file = url("--glossary"), !FileManager.default.isReadableFile(atPath: file.path) {
            fail("用語集のファイルを読めません", code: 64)
        }
        let store = url("--glossary").map { GlossaryStore(url: $0) } ?? config.glossary
        do { glossary = try await store.load() } catch { fail("用語集の形式を確認してください", code: 64) }
    }
    do {
        var generator = try Composition.generator(config)
        generator.glossary = glossary
        let result = try await generator.regenerate(
            transcript: transcript, meetingStart: start, output: OutputFolder(root: output))
        if !glossary.isEmpty {
            // 結果のファイル名や計測の JSON と混ざらないように、標準エラーへ書く。
            let list = result.corrections.map { "\($0.surface)→\($0.term) ×\($0.count)" }.joined(separator: "、")
            FileHandle.standardError.write(Data(("用語の補正: " + (list.isEmpty ? "なし" : list) + "\n").utf8))
        }
        if json {
            let data = try JSONEncoder().encode(result.seconds)
            print(String(decoding: data, as: UTF8.self))
        } else {
            print(result.file.path)
        }
    } catch MinutesGenerator.InputError.invalidTranscript {
        fail("文字起こしは本文のある UTF-8 の .txt を指定してください", code: 64)
    } catch CompositionError.templateUnreadable {
        fail("テンプレートを読めません")
    } catch is StoreError {
        fail("議事録を新規保存できません。保存先を確認してください")
    } catch {
        fail("議事録を再生成できません。モデルとサーバーの設定を確認してください")
    }
}
