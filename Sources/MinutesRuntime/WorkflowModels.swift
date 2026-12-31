import Foundation
import MinutesAudio
import MinutesCore
import MinutesLLM
import MinutesML
import MinutesPipeline

/// 公開日は原モデルまたは採用した重みの公開日。出典は docs/アーキテクチャ.md に記載。
package struct ModelRelease: Sendable, Equatable {
    package let name: String
    package let variant: String
    package let publishedOn: String
}

struct PackAsset: Sendable {
    let model: ModelRelease
    let path: String

    static let echo = Self(
        model: .init(name: "LocalVQE v1.4-AEC", variant: "200K · F32", publishedOn: "2026年6月14日"),
        path: "localvqe-v1.4-aec-200K-f32.gguf")
    static let separation = Self(
        model: .init(name: "NVIDIA Nemotron 3 Diarization", variant: "fast128", publishedOn: "2026年9月23日"),
        path: "nemotron")
    static let voice = Self(
        model: .init(name: "CAM++ + WeSpeaker", variant: "Core ML v2 · 448次元", publishedOn: "2026年11月1日"),
        path: "voice")
    static let generation = Self(
        model: .init(name: "Gemma 4 E4B IT", variant: "Q4_K_M", publishedOn: "2026年4月2日"),
        path: "gemma-4-E4B-it-Q4_K_M.gguf")
}

/// 認識器の実装、結果に書く識別子、起動前の検査。認識器を替えるときは、ここをまとめて替える。
struct SpeechModel: Sendable {
    let assets: HaasAssets

    static var standard: Self { Self(assets: .bundled) }

    let model = ModelRelease(name: "Haas-ja-v1.5", variant: "Q8_0", publishedOn: "2026年12月18日")
    let diagnosticName = "Haas-ja-v1.5 Q8_0"
    /// 保存済みの処理結果と同じ識別子を保つ。表示名の変更には連動させない。
    let engine = "Haas-ja-v1.5-Q8_0"

    var name: String { "\(model.name) · \(model.variant)" }
    var ready: Bool { assets.modelReady && assets.executableReady }

    func verify() throws { try assets.verify() }

    func makeTranscriber() -> any MicrophonePreparingTranscriber {
        HaasTranscriber(assets: assets, limit: Tuning.asrPauseLimit)
    }
}

/// 設定画面には表示に必要な値だけを渡す。モデルの読み込みや検証は行わない。
package struct WorkflowStep: Sendable, Equatable {
    package enum Stage: Sendable, CaseIterable {
        case echo, transcription, separation, voice, glossary, minutes
    }
    package let stage: Stage
    package let model: ModelRelease
}

/// 既存の実行単位を保つ。話者分離と照合は一つの処理、補正と生成は同じサーバーを使う。
/// 認識器と書き手は、重ねて処理できる型で返す。替えたときに、黙って直列だけになるのを防ぐ。
struct WorkflowModels: Sendable {
    let pack: ModelPack
    let speech: SpeechModel

    init(pack: ModelPack = .installed, speech: SpeechModel = .standard) {
        self.pack = pack
        self.speech = speech
    }

    var steps: [WorkflowStep] {
        WorkflowStep.Stage.allCases.map { stage in
            let model =
                switch stage {
                case .echo: PackAsset.echo.model
                case .transcription: speech.model
                case .separation: PackAsset.separation.model
                case .voice: PackAsset.voice.model
                case .glossary, .minutes: PackAsset.generation.model
                }
            return WorkflowStep(stage: stage, model: model)
        }
    }

    func makeWriter() -> any PreparingMinutesWriter {
        ManagedMinutesWriter(executable: ModelPack.helper, model: pack.generation)
    }

    func makeDiarizer() -> any Diarizing {
        SpeakerDiarizer(locations: pack.models)
    }

    func makeEchoCanceller() -> any EchoCancelling {
        LocalEchoCanceller(modelPath: pack.echo.path)
    }
}
