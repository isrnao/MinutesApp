import Foundation
import MinutesCore
import MinutesPipeline

/// 部品の組み立てに要る設定。コマンド版とアプリが、起動時に 1 か所で作る。
package struct PipelineConfiguration: Sendable {
    private(set) var workflow: WorkflowModels
    package static var standardSteps: [WorkflowStep] { WorkflowModels().steps }

    package var canTranscribe: Bool { workflow.speech.ready }
    /// 出力のフォルダ（`protocols/`・`recordings/` を作る所）。開発中は保管庫にしない。
    package var outputRoot: URL
    /// アプリのデータ（`speakers.json`・`stage_timing.jsonl`・ジョブの一覧）。
    package var dataDirectory: URL
    package var templateURL: URL
    package var micLabel: String
    /// 用語集（アプリのデータの場所）。
    package var glossary: GlossaryStore { Self.glossary(in: dataDirectory) }
    package static func glossary(in directory: URL) -> GlossaryStore {
        GlossaryStore(url: directory.appendingPathComponent("glossary.json"))
    }
    /// ジョブのたびに読む設定（アプリは defaults から読む）。
    package var jobOptions: @Sendable () -> JobOptions = { JobOptions() }

    package init(
        pack: ModelPack = .installed,
        outputRoot: URL,
        dataDirectory: URL = AppIdentity.defaultDataDirectory(),
        templateURL: URL = PipelineConfiguration.defaultTemplateURL,
        micLabel: String = "Me"
    ) {
        self.workflow = WorkflowModels(pack: pack)
        self.outputRoot = outputRoot
        self.dataDirectory = dataDirectory
        self.templateURL = templateURL
        self.micLabel = micLabel
    }

    /// .app では署名済みのResources、コマンド版ではSwiftPMのリソースを読む。
    package static var defaultTemplateURL: URL {
        if Bundle.main.bundleURL.pathExtension == "app", let resources = Bundle.main.resourceURL {
            return resources.appendingPathComponent("ja_v4.md")
        }
        return AppResources.directory.appendingPathComponent("ja_v4.md")
    }

    /// アプリの中で編集できる標準テンプレート（編集した写しはアプリのデータの場所）。
    package static func builtInTemplate(in directory: URL) -> BuiltInTemplate {
        BuiltInTemplate(original: defaultTemplateURL, edited: directory.appendingPathComponent("template.md"))
    }

    /// 名前を付けた人の声（アプリのデータの場所）。
    package var speakers: SpeakerStore { Self.speakers(in: dataDirectory) }
    package static func speakers(in directory: URL) -> SpeakerStore {
        SpeakerStore(url: directory.appendingPathComponent("speakers.json"))
    }
    package var stageTimingURL: URL { Self.stageTimingURL(in: dataDirectory) }
    package static func stageTimingURL(in directory: URL) -> URL {
        directory.appendingPathComponent("stage_timing.jsonl")
    }
}
