import Foundation
import MinutesML
import MinutesPipeline
import Testing

@testable import MinutesRuntime

@Suite struct WorkflowModelsTests {
    @Test func settingsDescribeTheProductionWorkflow() throws {
        let config = PipelineConfiguration(outputRoot: FileManager.default.temporaryDirectory)
        let steps = PipelineConfiguration.standardSteps
        #expect(steps == config.workflow.steps)
        #expect(steps.map(\.stage) == [.echo, .transcription, .separation, .voice, .glossary, .minutes])
        #expect(
            steps.map(\.model.name) == [
                "LocalVQE v1.4-AEC", "Haas-ja-v1.5", "NVIDIA Nemotron 3 Diarization", "ReDimNet2 B3",
                "Gemma 4 E4B IT", "Gemma 4 E4B IT",
            ])
        #expect(
            steps.map(\.model.variant) == ["200K · F32", "Q8_0", "fast128", "vb2+vox2+cnc2_v0-lm", "Q4_K_M", "Q4_K_M"])
        #expect(
            steps.map(\.model.publishedOn) == [
                "2026年6月14日", "2026年12月18日", "2026年9月23日", "2026年7月6日", "2026年4月2日", "2026年4月2日",
            ])
        let dependencies = try Composition.dependencies(config)
        #expect(dependencies.transcriber is HaasTranscriber)
        #expect(dependencies.transcriptionEngine == "Haas-ja-v1.5-Q8_0")
        #expect(dependencies.writer != nil)
        #expect(dependencies.echoCanceller != nil)
        #expect(StandaloneDiagnostics.inspect(verify: false).transcriptionModel == "Haas-ja-v1.5 Q8_0")
    }

    @Test func assetLocationsRemainRelativeToTheSelectedPack() {
        let root = URL(fileURLWithPath: "/example/Models/v2", isDirectory: true)
        let pack = ModelPack(root: root)
        #expect(pack.generation == root.appendingPathComponent("gemma-4-E4B-it-Q4_K_M.gguf"))
        #expect(pack.echo == root.appendingPathComponent("localvqe-v1.4-aec-200K-f32.gguf"))
        #expect(pack.models.nemotronDirectory == root.appendingPathComponent("nemotron"))
        #expect(pack.models.voiceModel == root.appendingPathComponent("ReDimNet2B3.mlmodelc"))
    }
}
