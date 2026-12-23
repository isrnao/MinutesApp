import Testing

@testable import MinutesML

@Suite struct OfflineGuardTests {
    @Test func enableTurnsOnOfflineMode() {
        OfflineGuard.enable()
        #expect(OfflineGuard.isEnabled)
    }
}
