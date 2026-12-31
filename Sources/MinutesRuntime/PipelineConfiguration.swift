import Foundation
import MinutesCore
import MinutesPipeline

/// 部品の組み立てに要る設定。コマンド版とアプリが、起動時に 1 か所で作る。
package struct PipelineConfiguration: Sendable {
    private(set) var workflow: WorkflowModels
    package static var standardSteps: [WorkflowStep] { WorkflowModels().steps }

    package var canTranscribe: Bool { workflow.speech.ready }
    /// 出力のフォルダ（`議事録/`・`録音/` を作る所）。開発中は保管庫にしない。
    package var outputRoot: URL
    /// アプリのデータ（`voices.json`・`processing_times.jsonl`・ジョブの一覧）。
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
        micLabel: String = SpeakerLabel.ownSide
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
        SpeakerStore(url: dataFile(.voices, in: directory))
    }
    package var stageTimingURL: URL { Self.stageTimingURL(in: dataDirectory) }
    package static func stageTimingURL(in directory: URL) -> URL {
        dataFile(.processingTimes, in: directory)
    }

    /// 前の版から名前を替えた、アプリのデータのファイル。
    private enum DataFile: String, CaseIterable {
        case voices = "voices.json"
        case processingTimes = "processing_times.jsonl"

        var former: String {
            switch self {
            case .voices: "speakers.json"
            case .processingTimes: "stage_timing.jsonl"
            }
        }
    }

    /// 前の版の名前のファイルしか無ければ、その場所を返す。ここでは名前を替えない
    /// （コマンド版やテストから呼んでも、動いているアプリのファイルを動かさないため）。
    private static func dataFile(_ file: DataFile, in directory: URL) -> URL {
        let current = directory.appendingPathComponent(file.rawValue)
        let former = directory.appendingPathComponent(file.former)
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
        return !exists(current) && exists(former) ? former : current
    }

    /// 前の版のファイルの名前を替える。アプリの起動の始めに、ほかの部品がファイルを開く前に呼ぶ。
    /// 写しは残さない（画面で声を削除しても、前のファイルに残ってしまうため）。替えられなければ、前のファイルを使い続ける。
    package static func renameFormerDataFiles(in directory: URL) {
        for file in DataFile.allCases {
            // 今の名前のファイルがあれば失敗し、どちらも変わらない。
            try? FileManager.default.moveItem(
                at: directory.appendingPathComponent(file.former),
                to: directory.appendingPathComponent(file.rawValue))
        }
    }
}
