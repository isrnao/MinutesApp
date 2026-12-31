import Foundation

/// 単独動作に必要なファイルだけを検査する。推論、サーバーの起動、旧環境への接続は行わない。
package struct StandaloneDiagnostics: Codable, Equatable, Sendable {
    package enum Verification: String, Codable, Sendable {
        case unchecked, incomplete, invalid, verified
    }

    package let missing: [String]
    package let helperExecutable: Bool
    /// 文字起こしの実行ファイルとモデル。検証したときは、モデルの中身まで確かめた結果。
    package let transcriberExecutable: Bool
    package let templateReadable: Bool
    /// 専用モデル一式だけの結果。文字起こしのモデルはアプリの一部なので、直し方が違う（追加ではなく入れ直し）。
    package let verification: Verification
    package private(set) var transcriptionModel = SpeechModel.standard.diagnosticName
    package private(set) var transcriptionMode = "verbatim"
    package var passed: Bool {
        verification == .verified && helperExecutable && transcriberExecutable && templateReadable
    }

    package static func inspect(
        pack: ModelPack = .installed, helper: URL = ModelPack.helper,
        template: URL = PipelineConfiguration.defaultTemplateURL, verify: Bool
    ) -> Self {
        let missing = pack.missing.sorted()
        let result: Verification
        if !missing.isEmpty {
            result = .incomplete
        } else if verify {
            result = (try? pack.verify()) == nil ? .invalid : .verified
        } else {
            result = .unchecked
        }
        let executable =
            (try? helper.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            && FileManager.default.isExecutableFile(atPath: helper.path)
        let text = try? String(contentsOf: template, encoding: .utf8)
        let speech = SpeechModel.standard
        let canRun = verify ? (try? speech.verify()) != nil : speech.ready
        return Self(
            missing: missing, helperExecutable: executable, transcriberExecutable: canRun,
            templateReadable: text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
            verification: result)
    }

    package static func verifyASR() throws { try SpeechModel.standard.verify() }

    package static func install(from url: URL) throws {
        try SpeechModel.standard.verify()
        try ModelPack.selected(at: url).install()
    }

    /// install が仮置き先の全ファイルを検査済みのため、直後の再ハッシュを避ける。
    package func afterSuccessfulImport() -> Self {
        guard missing.isEmpty else { return self }
        return Self(
            missing: missing, helperExecutable: helperExecutable, transcriberExecutable: transcriberExecutable,
            templateReadable: templateReadable,
            verification: .verified)
    }

    package var summary: String {
        var messages: [String] = []
        switch verification {
        case .unchecked: messages.append("モデルあり（未検証）")
        case .incomplete: messages.append("専用モデルの不足 \(missing.count) 項目")
        case .invalid: messages.append("モデルの検証に失敗")
        case .verified: messages.append("モデル検証済み（\(SpeechModel.standard.name)）")
        }
        if !helperExecutable { messages.append("同梱 llama-server が利用できません") }
        if !transcriberExecutable { messages.append("同梱の \(SpeechModel.standard.name) が利用できません") }
        if !templateReadable { messages.append("標準テンプレートが読めません") }
        return messages.joined(separator: "。")
    }
}
