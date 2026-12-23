import FluidAudio
import Foundation

/// モデルの置き場所。専用モデルのルートから Runtime が組み立てる。
public struct ModelLocations: Sendable, Equatable {
    /// Nemotron 3 のフォルダの一番上（`learnable_sil_emb.bin` と `monolithic/v2/…` がある所）。
    public var nemotronDirectory: URL
    /// ReDimNet2 B3（自分で CoreML に変換したもの）。
    public var voiceModel: URL

    public init(nemotronDirectory: URL, voiceModel: URL) {
        self.nemotronDirectory = nemotronDirectory
        self.voiceModel = voiceModel
    }

    /// Nemotron 3（fast128）に要るファイル。
    static let nemotronFiles = [
        NemotronDiarizer.modelFileName,
        "learnable_sil_emb.bin",
    ]

    public func missingNemotronFiles(fileManager: FileManager = .default) -> [String] {
        Self.nemotronFiles.filter {
            !fileManager.fileExists(atPath: nemotronDirectory.appendingPathComponent($0).path)
        }
    }

    public var hasVoiceModel: Bool { FileManager.default.fileExists(atPath: voiceModel.path) }
}
