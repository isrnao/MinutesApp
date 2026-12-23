import Foundation
import MinutesCore
import Testing

@testable import MinutesPipeline

@Suite struct SpeakerStoreTests {
    @Test func resumingAfterSavingVoicesDoesNotLearnTwice() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("speakers.json")
        func apply(_ id: UUID) async throws {
            _ = try await SpeakerStore(url: url).learn(
                jobID: id, mapping: ["A": "甲", "B": "甲", "C": "乙"],
                embeddings: ["A": [1, 0], "B": [0, 1], "C": [1, 0]],
                speakingTimes: ["A": 90, "B": 90], excludedLabels: ["C"], now: Date())
        }
        let first = UUID()
        try await apply(first)
        let original = try Data(contentsOf: url)
        try await apply(first)
        #expect(try Data(contentsOf: url) == original)
        try await apply(UUID())
        try await apply(first)
        let speakers = try await SpeakerStore(url: url).load()
        #expect(speakers.count == 1)
        let speaker = try #require(speakers.first)
        #expect(speaker.learningJobIDs.count == 2)
        #expect(speaker.useCount == 4)
        #expect(speaker.average?.count == 4)
    }
    @Test func editsPreserveVoiceUntilExplicitlyCleared() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SpeakerStore(url: directory.appendingPathComponent("speakers.json"))
        let added = try await store.edit(.add(" 甲 "), snapshot: [])
        #expect(added == [KnownVoice(name: "甲", embeddings: [])])
        _ = try await store.learn(
            jobID: UUID(), mapping: ["A": "甲"], embeddings: ["A": [1, 0]], speakingTimes: ["A": 90],
            excludedLabels: [], now: Date())
        await #expect(throws: SpeakerStore.EditError.changed) {
            try await store.edit(.delete(0), snapshot: added)
        }
        let learned = try await store.load()
        var expected = try #require(learned.first)
        #expect(expected.average != nil)
        expected.name = "乙"
        let renamed = try await store.edit(.rename(0, "乙"), snapshot: learned)
        #expect(renamed == [expected])
        #expect(try await store.load() == renamed)
        let cleared = try await store.edit(.forgetVoice(0), snapshot: renamed)
        expected.embeddings = []
        expected.average = nil
        #expect(cleared == [expected])
        _ = try await store.edit(.delete(0), snapshot: cleared)
        #expect(try await store.load().isEmpty)
    }

    @Test func rejectsInvalidEditsAndUnreadableFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("speakers.json")
        let store = SpeakerStore(url: url)
        let first = try await store.edit(.add("甲"), snapshot: [])
        let both = try await store.edit(.add("乙"), snapshot: first)
        await #expect(throws: SpeakerStore.EditError.duplicate) {
            try await store.edit(.rename(1, " 甲 "), snapshot: both)
        }
        await #expect(throws: SpeakerStore.EditError.invalidName) {
            try await store.edit(.add(" "), snapshot: both)
        }
        #expect(try await store.load() == both)
        let broken = Data("[".utf8)
        try broken.write(to: url)
        await #expect(throws: StoreError.unreadableSpeakers) {
            try await store.edit(.add("丙"), snapshot: [])
        }
        #expect(try Data(contentsOf: url) == broken)
    }
}
