import CryptoKit
import Foundation
import MinutesAudio
import MinutesCore
import MinutesML
import MinutesPipeline
import Testing

@testable import MinutesRuntime

@Suite struct ModelPackTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test func digestCoversWholeBlocksAndTail() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sample")
        for size in [0, 1_048_576, 2_097_159] {
            var data = Data(repeating: 42, count: size)
            if size > 0 { data[size - 1] = 11 }
            try data.write(to: file)
            let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            #expect(try ModelPack.digest(file) == expected)
        }
    }

    @Test func incompleteImportLeavesNoActivePack() throws {
        let pack = ModelPack(root: directory)
        let destination = ModelPack(root: directory.appendingPathComponent("v2"))
        #expect(pack.missing.count == 8)
        #expect(throws: ModelPack.PackError.incomplete) { try pack.install(to: destination) }
        #expect(!FileManager.default.fileExists(atPath: destination.root.path))
    }

    @Test func diagnosticsOnlyChecksDedicatedFilesAndNeverRunsTheHelper() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let pack = ModelPack(root: directory.appendingPathComponent("v2"))
        let helper = directory.appendingPathComponent("helper")
        let template = directory.appendingPathComponent("template")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let initial = StandaloneDiagnostics.inspect(pack: pack, helper: directory, template: template, verify: true)
        #expect(initial.missing == pack.missing.sorted())
        #expect(!initial.helperExecutable && !initial.templateReadable)
        #expect(initial.verification == .incomplete)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        try Data("内蔵".utf8).write(to: template)
        let partial = StandaloneDiagnostics.inspect(pack: pack, helper: helper, template: template, verify: true)
        #expect(partial.helperExecutable && partial.templateReadable)
        #expect(!partial.passed)
        #expect(!FileManager.default.fileExists(atPath: pack.root.path))
        let json = try JSONEncoder().encode(partial)
        #expect(!String(decoding: json, as: UTF8.self).contains(directory.lastPathComponent))
    }

    @Test func emptyModelPlaceholdersCannotPassDiagnostics() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let pack = ModelPack(root: directory)
        for item in pack.missing {
            let url = directory.appendingPathComponent(item)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        #expect(pack.missing.isEmpty)
        #expect(StandaloneDiagnostics.inspect(pack: pack, verify: false).verification == .unchecked)
        let status = StandaloneDiagnostics.inspect(pack: pack, verify: true)
        #expect(status.verification == .invalid)
        #expect(!status.passed)
    }

    /// 配布用ディスクイメージの一番上と、中の Models のどちらを選んでも同じ一式を使う。
    @Test func selectionAcceptsParentOfModels() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let models = ModelPack(root: directory.appendingPathComponent("Models", isDirectory: true))
        try FileManager.default.createDirectory(at: models.root, withIntermediateDirectories: true)
        // そろっていないうちは、選んだ場所の不足として扱う。
        #expect(ModelPack.selected(at: directory).root.path == directory.path)
        for item in models.missing {
            let url = models.root.appendingPathComponent(item)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        #expect(ModelPack.selected(at: directory).root.path == models.root.path)
        #expect(ModelPack.selected(at: models.root).root.path == models.root.path)
    }

    @Test func existingPackIsNeverReplaced() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pack = ModelPack(root: directory)
        try Data("abc".utf8).write(to: pack.echo)
        #expect(throws: ModelPack.PackError.alreadyInstalled) { try pack.install(to: pack) }
        #expect(try ModelPack.digest(pack.echo) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func bundledModelsAreUsedOnlyWhenTheAppContainsThem() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let models = directory.appendingPathComponent("Models", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(ModelPack.bundled(in: directory) == nil)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        #expect(ModelPack.bundled(in: directory)?.root.path == models.path)
        // 同梱していない組み立てでは、これまでの場所を使う。
        #expect(ModelPack.bundled == nil)
        #expect(ModelPack.installed.root.path.hasSuffix("/MinutesApp/Models/v3"))
    }

    @Test func defaultPackAlwaysUsesDedicatedDirectory() {
        let config = PipelineConfiguration(outputRoot: directory)
        #expect(config.workflow.pack.root == ModelPack.installed.root)
        #expect(config.workflow.pack.models == ModelPack.installed.models)
        #expect(config.workflow.pack.echo.path == ModelPack.installed.echo.path)
    }

    @Test func missingTranscriberPreventsReadyStatus() {
        let status = StandaloneDiagnostics(
            missing: [], helperExecutable: true, transcriberExecutable: false,
            templateReadable: true, verification: .verified)
        #expect(!status.passed)
        #expect(!status.afterSuccessfulImport().passed)
    }

    @Test func explicitPackDoesNotMixWithLegacyModels() {
        let config = PipelineConfiguration(pack: ModelPack(root: directory), outputRoot: directory)
        #expect(config.workflow.pack.models.nemotronDirectory.deletingLastPathComponent().path == directory.path)
        #expect(config.workflow.pack.echo.path == ModelPack(root: directory).echo.path)
    }
}
