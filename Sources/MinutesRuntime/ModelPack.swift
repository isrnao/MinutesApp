import CryptoKit
import Foundation
import MinutesCore
import MinutesML

/// 旧版と混ざらない、アプリ専用のローカル資産。モデルと実行ファイルを分ける。
package struct ModelPack: Sendable {
    package let root: URL
    package init(root: URL) { self.root = root }

    /// 使うモデル。アプリに同梱されていればそれを直接読み、無ければ取り込んだものを使う。
    package static var installed: ModelPack {
        bundled
            ?? ModelPack(
                root: AppIdentity.defaultDataDirectory().appendingPathComponent("Models/v3", isDirectory: true))
    }

    /// アプリに同梱したモデル。Mac App Store 版だけが持ち、署名の範囲に入るので書き換えない。
    package static var bundled: ModelPack? { bundled(in: AppResources.directory) }

    static func bundled(in resources: URL) -> ModelPack? {
        let root = resources.appendingPathComponent("Models", isDirectory: true)
        return FileManager.default.fileExists(atPath: root.path) ? ModelPack(root: root) : nil
    }

    var models: ModelLocations {
        ModelLocations(
            nemotronDirectory: root.appendingPathComponent(PackAsset.separation.path),
            voiceModel: root.appendingPathComponent(PackAsset.voice.path))
    }
    var echo: URL { root.appendingPathComponent(PackAsset.echo.path) }
    var generation: URL { root.appendingPathComponent(PackAsset.generation.path) }

    /// 配布用 .app では Contents/Helpers 配下。CLI の場合は実行ファイル横の Helpers。
    static var helper: URL {
        let bundle = Bundle.main
        if let binary = bundle.executableURL, binary.lastPathComponent == "minutes-asr" {
            return binary.deletingLastPathComponent().appendingPathComponent("llama-server")
        }
        let base =
            bundle.bundleURL.pathExtension == "app"
            ? bundle.bundleURL.appendingPathComponent("Contents")
            : (bundle.executableURL?.deletingLastPathComponent() ?? bundle.bundleURL)
        return base.appendingPathComponent("Helpers/llama-server")
    }

    package var missing: [String] {
        var result = models.missingNemotronFiles().map { PackAsset.separation.path + "/" + $0 }
        result += models.missingVoiceFiles.map { PackAsset.voice.path + "/" + $0 }
        for item in [echo, generation] where !FileManager.default.isReadableFile(atPath: item.path) {
            result.append(item.lastPathComponent)
        }
        return result
    }

    /// 利用者が選んだ場所からモデル一式を決める。配布用ディスクイメージの一番上を選んだ場合は中の Models を使う。
    package static func selected(at url: URL) -> ModelPack {
        let direct = ModelPack(root: url)
        let nested = ModelPack(root: url.appendingPathComponent("Models", isDirectory: true))
        return !direct.missing.isEmpty && nested.missing.isEmpty ? nested : direct
    }

    package enum PackError: Error, Equatable {
        case incomplete, incompatible, invalidFile, alreadyInstalled, noSpace
    }

    static func digest(_ file: URL) throws -> String {
        let stream = try FileHandle(forReadingFrom: file)
        defer { try? stream.close() }
        var hash = SHA256()
        // FileHandle の一時オブジェクトをモデル全体の検証が終わるまで保持しない。
        while let block = try autoreleasepool(invoking: { try stream.read(upToCount: 1024 * 1024) }), !block.isEmpty {
            hash.update(data: block)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func sharedHashes() throws -> [String: String] {
        let url = AppResources.directory.appendingPathComponent("shared_models.json")
        guard try Self.digest(url) == "3dededc9904af62a1b6ce1818b174a7cd7d886f6cad432b85fb9670f70439b9e" else {
            throw PackError.incompatible
        }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
    }

    private func listedHashes(_ url: URL) throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
    }

    private func inventory() throws -> [String: Int64] {
        guard missing.isEmpty else { throw PackError.incomplete }
        let fm = FileManager.default
        var files: [String: Int64] = [:]
        func visit(_ relative: String) throws {
            let url = root.appendingPathComponent(relative)
            let info = try url.resourceValues(forKeys: [
                .isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey,
            ])
            guard info.isSymbolicLink != true else { throw PackError.invalidFile }
            if info.isDirectory == true {
                for name in try fm.contentsOfDirectory(atPath: url.path) where !name.hasPrefix(".") {
                    try visit(relative + "/" + name)
                }
            } else {
                guard info.isRegularFile == true, let size = info.fileSize else { throw PackError.invalidFile }
                files[relative] = Int64(size)
            }
        }
        for entry in [
            PackAsset.separation.path, PackAsset.voice.path, PackAsset.echo.path, PackAsset.generation.path,
        ] {
            try visit(entry)
        }
        guard Set(try sharedHashes().keys) == Set(files.keys) else { throw PackError.incompatible }
        return files
    }

    package func verify() throws {
        _ = try inventory()
        let expected = try sharedHashes()
        let manifest = root.appendingPathComponent("checksums.json")
        guard try manifest.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
            try listedHashes(manifest) == expected
        else { throw PackError.incompatible }
        for (path, hash) in expected {
            guard try Self.digest(root.appendingPathComponent(path)) == hash else { throw PackError.incompatible }
        }
    }

    /// 同一ボリュームの仮置きで検証したものだけを公開。既存の版は置き換えない。
    package func install(to destination: ModelPack = .installed) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.root.path) else { throw PackError.alreadyInstalled }
        let files = try inventory()
        let parent = destination.root.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let space = try parent.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let space, Int64(space) < files.values.reduce(0, +) { throw PackError.noSpace }
        let staging = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        var hashes: [String: String] = [:]
        for path in files.keys.sorted() {
            let source = root.appendingPathComponent(path)
            let target = staging.appendingPathComponent(path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            hashes[path] = try Self.digest(source)
            try fm.copyItem(at: source, to: target)
        }
        let existing = root.appendingPathComponent("checksums.json")
        if fm.fileExists(atPath: existing.path) {
            let expected = try listedHashes(existing)
            guard expected == hashes else { throw PackError.incompatible }
        }
        try JSONEncoder().encode(hashes).write(to: staging.appendingPathComponent("checksums.json"), options: .atomic)
        try ModelPack(root: staging).verify()
        try fm.moveItem(at: staging, to: destination.root)
    }
}
