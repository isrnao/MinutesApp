import Darwin
import Foundation
import MinutesAudio
import MinutesCore
import MinutesLLM
import MinutesML
import MinutesPipeline

package enum CompositionError: Error, Sendable, Equatable {
    case templateUnreadable
}

package enum Composition {
    package static func enableOfflineMode() { OfflineGuard.enable() }
    private static func makeGate() -> HeavyWorkGate {
        HeavyWorkGate(lockURL: AppIdentity.defaultDataDirectory().appendingPathComponent("models.lock"))
    }

    // 起動前からのメモリ圧迫も検出する。読めない環境では追加の並列処理を行わない。
    static func memoryPressure() -> Bool {
        var level: Int32 = 0
        var size = MemoryLayout.size(ofValue: level)
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) != 0 || level != 1
    }

    /// 録音やメモリ圧迫中は提案を見送る。CLI・議事録生成と同じモデルロックを使う。
    @concurrent package static func suggestNote(_ input: GlossarySuggestion) async throws -> String? {
        try await makeGate().withPermit(.minutesGeneration) {
            guard !hasRecording(), !memoryPressure() else { throw CancellationError() }
            let writer = ManagedMinutesWriter(executable: ModelPack.helper, model: ModelPack.installed.generation)
            let reply = try await writer.suggestNote(input.prompt)
            return GlossarySuggestion.note(from: reply, term: input.term)
        }
    }

    static func hasRecording() -> Bool {
        let directory = AppIdentity.defaultDataDirectory().appendingPathComponent("recordings-staging")
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .contains { RecordingFiles.marked(by: $0, in: directory) != nil }
        } catch CocoaError.fileReadNoSuchFile { return false } catch { return true }
    }

    /// 再生成では音声認識・話者分離・学習の部品を組み立てない。
    package static func generator(
        _ configuration: PipelineConfiguration
    ) throws(CompositionError) -> MinutesGenerator {
        guard let template = try? String(contentsOf: configuration.templateURL, encoding: .utf8),
            !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw .templateUnreadable }
        return MinutesGenerator(
            writer: configuration.workflow.makeWriter(),
            template: template,
            gate: makeGate(), allowsOverlap: { !memoryPressure() && !hasRecording() })
    }

    /// 本物の部品で組み立てる。FluidAudio の取得は、ここより前に止めておく（`OfflineGuard.enable()`）。
    package static func dependencies(
        _ configuration: PipelineConfiguration,
        generateMinutes: Bool = true
    ) throws(CompositionError) -> PipelineDependencies {
        OfflineGuard.enable()
        let generator = generateMinutes ? try generator(configuration) : nil
        let workflow = configuration.workflow
        var deps = PipelineDependencies(
            audio: LocalAudio(),
            transcriber: workflow.speech.makeTranscriber(),
            transcriptionEngine: workflow.speech.engine,
            diarizer: workflow.makeDiarizer(),
            writer: generator?.writer,
            speakers: configuration.speakers,
            timing: ProcessingTimeLog(url: configuration.stageTimingURL),
            output: OutputFolder(root: configuration.outputRoot),
            gate: generator?.gate ?? makeGate(),
            template: generator?.template ?? "",
            micLabel: configuration.micLabel,
            echoCanceller: workflow.makeEchoCanceller(),
            glossary: configuration.glossary,
            jobOptions: configuration.jobOptions
        )
        deps.underMemoryPressure = { memoryPressure() }
        deps.isRecording = { hasRecording() }
        return deps
    }
}
