import Foundation
import MinutesCore
import MinutesPipeline
import MinutesRuntime

// コマンド版の入口。部品を組み立てる前に、FluidAudio の取得を止める。
Composition.enableOfflineMode()

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

/// 1 件を処理する。bench なら議事録を作らず、時間とメモリを出す。
func runJob(_ arguments: [String], bench: Bool) async {
    let options: RunOptions
    do {
        options = try RunOptions.parse(arguments)
    } catch {
        fail("\(error)\n\n\(RunOptions.usage)", code: 64)
    }
    let pack = options.modelRoot.map { ModelPack(root: $0) } ?? .installed
    var configuration = PipelineConfiguration(pack: pack, outputRoot: options.outputRoot)
    if let data = options.dataDirectory { configuration.dataDirectory = data }
    if let template = options.templateURL { configuration.templateURL = template }
    let jobOptions = JobOptions(includeMicrophone: options.includeMicrophone)
    configuration.jobOptions = { jobOptions }

    let dependencies: PipelineDependencies
    do {
        dependencies = try Composition.dependencies(configuration, generateMinutes: !bench)
    } catch {
        fail("テンプレートが読めません: \(configuration.templateURL.path)")
    }
    let spec = JobSpec(
        title: options.title, meetingStart: options.meetingStart, enqueuedAt: Date(), audio: options.audio)
    let report = await JobRunner(dependencies: dependencies).run(
        spec,
        naming: FixedNamingResolver(overrides: options.names, confirmed: options.learn, excluded: options.excluded))

    if options.json || bench {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(report) { print(String(decoding: data, as: UTF8.self)) }
    } else {
        print("\(report.state.rawValue): \(report.name)")
        if let reason = report.failureMessage { print("理由: \(reason)") }
        if let path = report.protocolPath { print("議事録: \(path)") }
        if let path = report.transcriptPath { print("文字起こし: \(path)") }
        for warning in report.warnings { print("警告: \(warning.message)") }
    }
    if report.state != .done { exit(1) }
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "run":
    await runJob(Array(arguments.dropFirst()), bench: false)
case "regenerate":
    await regenerate(Array(arguments.dropFirst()))
case "bench":
    await runJob(Array(arguments.dropFirst()), bench: true)
case "doctor", "install-models", "verify-models":
    let installing = arguments.first == "install-models"
    guard arguments.count == 2 || (!installing && arguments.count == 1) else { fail(RunOptions.usage, code: 64) }
    let pack =
        arguments.count == 2
        ? ModelPack.selected(at: URL(fileURLWithPath: arguments[1], isDirectory: true)) : ModelPack.installed
    if arguments.first == "doctor" {
        let status = StandaloneDiagnostics.inspect(pack: pack, verify: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(status) else { fail("診断結果を出力できません") }
        print(String(decoding: data, as: UTF8.self))
        exit(status.passed ? 0 : 1)
    }
    do {
        try StandaloneDiagnostics.verifyASR()
        if installing { try pack.install() } else { try pack.verify() }
        print(installing ? "モデルを取り込みました" : "モデルの検査に合格しました")
    } catch let reason as ModelPack.PackError {
        fail("モデルの検査・取り込みに失敗しました（\(reason)）。不足ファイル数 \(pack.missing.count)")
    } catch {
        fail("モデルのファイルを読み書きできません")
    }
case "version", "--version":
    print("\(AppIdentity.displayName) \(AppIdentity.version)")
case nil, "help", "--help", "-h":
    print(RunOptions.usage)
default:
    fail("知らないコマンドです。minutes help を見てください。", code: 64)
}
