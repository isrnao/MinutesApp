import FluidAudio
import Foundation

/// モデルの置き場所。専用モデルのルートから Runtime が組み立てる。
package struct ModelLocations: Sendable, Equatable {
    /// Nemotron 3 のフォルダの一番上（`learnable_sil_emb.bin` と `monolithic/v2/…` がある所）。
    package var nemotronDirectory: URL
    /// CAM++、WeSpeaker と補正係数を置くフォルダ。
    package var voiceModel: URL

    package init(nemotronDirectory: URL, voiceModel: URL) {
        self.nemotronDirectory = nemotronDirectory
        self.voiceModel = voiceModel
    }

    /// Nemotron 3（fast128）に要るファイル。
    static let nemotronFiles = [
        NemotronDiarizer.modelFileName,
        "learnable_sil_emb.bin",
    ]

    package func missingNemotronFiles(fileManager: FileManager = .default) -> [String] {
        Self.nemotronFiles.filter {
            !fileManager.fileExists(atPath: nemotronDirectory.appendingPathComponent($0).path)
        }
    }

    static let preprocessor = "CamPlusPreprocessor_v2.mlmodelc"
    static let camp = "CamPlusPlus_v2.mlmodelc"
    static let weSpeaker = "wespeaker_v2.mlmodelc"
    static let calibration = "calibration.bin"

    package var missingVoiceFiles: [String] {
        [Self.preprocessor, Self.camp, Self.weSpeaker, Self.calibration].filter {
            !FileManager.default.isReadableFile(atPath: voiceModel.appendingPathComponent($0).path)
        }
    }
    package var hasVoiceModel: Bool { missingVoiceFiles.isEmpty }
}
