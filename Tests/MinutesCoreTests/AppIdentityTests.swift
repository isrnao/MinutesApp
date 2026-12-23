import Foundation
import Testing

@testable import MinutesCore

@Suite struct AppIdentityTests {
    @Test func dataDirectoryIsSeparateFromCurrentApp() {
        let directory = AppIdentity.defaultDataDirectory()
        // 元にした meeting-transcriber の場所と混ざらない。
        #expect(directory.lastPathComponent == "MinutesApp")
        #expect(!directory.path.contains("MeetingTranscriber"))
    }

    @Test func bundleIdentifierDiffersFromCurrentApp() {
        #expect(AppIdentity.bundleIdentifier != "app.meetingtranscriber")
    }
}
