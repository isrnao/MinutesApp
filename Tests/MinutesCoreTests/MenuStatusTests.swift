import Testing

@testable import MinutesCore

@Suite struct MenuStatusTests {
    /// 10 分の会議、補正なし。議事録の作成の見込みは 85 秒。
    private func running(_ stage: JobStage, elapsed: Double) -> ProcessingProgress {
        ProcessingEstimator().progress(.running(stage, elapsed: elapsed), audioSeconds: 600)
    }

    private func summary(
        _ progress: ProcessingProgress?, queued: Int = 0, awaitingNames: Int = 0, busy: Bool = true
    ) -> ProcessingSummary {
        ProcessingSummary(progress: progress, queued: queued, awaitingNames: awaitingNames, busy: busy)
    }

    @Test func showsNothingWhenIdle() {
        let idle = summary(nil, busy: false)
        #expect(idle.lines.isEmpty)
        #expect(idle.namingTitle == nil)
    }

    @Test func analysisShowsOnlyTheCurrentStep() {
        #expect(summary(running(.transcribing, elapsed: 0)).lines == ["文字起こし中"])
        #expect(summary(running(.diarizing, elapsed: 0)).lines == ["話者ごとに整理中"])
    }

    @Test(arguments: [
        (0.0, "議事録を作成中・残り約2分"),
        (25, "議事録を作成中・残り約1分"),
        (26, "議事録を作成中・残り1分未満"),
        // 見込みちょうどは、まだ超過にしない。
        (85, "議事録を作成中・残り1分未満"),
        (86, "議事録の作成に時間がかかっています"),
    ])
    func writingShowsRemainingTimeUntilOverdue(elapsed: Double, expected: String) {
        #expect(summary(running(.generatingProtocol, elapsed: elapsed)).lines == [expected])
    }

    @Test func overdueNamesTheStep() {
        #expect(summary(running(.transcribing, elapsed: 39)).lines == ["文字起こしに時間がかかっています"])
        #expect(summary(running(.diarizing, elapsed: 15)).lines == ["話者の整理に時間がかかっています"])
    }

    @Test func unknownRemainingTimeIsNotInvented() {
        let unknown = ProcessingProgress(
            step: .generatingProtocol, percent: 40, remainingMinutes: nil, overdue: false)
        #expect(summary(unknown).lines == ["議事録を作成中"])
    }

    @Test func namingWaitIsOneButtonWithoutProgress() {
        let waiting = ProcessingEstimator().progress(.awaitingNames, audioSeconds: 600)
        let one = summary(waiting, awaitingNames: 1, busy: false)
        #expect(one.namingTitle == "話者を確認…")
        #expect(one.lines.isEmpty)
        let two = summary(waiting, awaitingNames: 2, busy: false)
        #expect(two.namingTitle == "話者を確認（2件）…")
        #expect(two.lines.isEmpty)
    }

    @Test func namingAndAnotherMeetingAreShownTogether() {
        let both = summary(running(.transcribing, elapsed: 0), queued: 2, awaitingNames: 1)
        #expect(both.namingTitle == "話者を確認…")
        #expect(both.lines == ["文字起こし中　ほか2件待ち"])
    }

    @Test func queuedMeetingsHideTheRemainingTime() {
        #expect(
            summary(running(.generatingProtocol, elapsed: 0), queued: 2).lines == ["議事録を作成中　ほか2件待ち"])
        #expect(
            summary(running(.generatingProtocol, elapsed: 86), queued: 2).lines == [
                "議事録の作成に時間がかかっています", "ほか2件待ち",
            ])
    }

    @Test func busyWithoutAStepIsOneLine() {
        #expect(summary(nil).lines == ["処理中"])
        // 確認待ちの一覧が空になった直後。対象の無いボタンは出さない。
        let waiting = ProcessingEstimator().progress(.awaitingNames, audioSeconds: 600)
        let resolved = summary(waiting)
        #expect(resolved.namingTitle == nil)
        #expect(resolved.lines == ["処理中"])
    }

    @Test func nothingStaleRemainsAsOneMeetingAdvances() {
        let waiting = ProcessingEstimator().progress(.awaitingNames, audioSeconds: 600)
        let steps = [
            summary(running(.diarizing, elapsed: 0)), summary(waiting, awaitingNames: 1, busy: false),
            summary(running(.generatingProtocol, elapsed: 0)), summary(nil, busy: false),
        ]
        #expect(steps.map(\.namingTitle) == [nil, "話者を確認…", nil, nil])
        #expect(steps.map(\.lines) == [["話者ごとに整理中"], [], ["議事録を作成中・残り約2分"], []])
    }

    // MARK: - アイコンと読み上げ

    private func icon(
        recording: Bool = false, permissionMissing: Bool = false, watching: Bool = false,
        progress: ProcessingProgress? = nil, awaitingNames: Int = 0, busy: Bool = false
    ) -> MenuBarIcon {
        MenuBarIcon(
            recording: recording, permissionMissing: permissionMissing, watching: watching, progress: progress,
            awaitingNames: awaitingNames, busy: busy)
    }

    @Test func iconFollowsThePriority() {
        let writing = running(.generatingProtocol, elapsed: 0)
        #expect(
            icon(recording: true, permissionMissing: true, watching: true, progress: writing, awaitingNames: 1)
                == .recording)
        #expect(
            icon(permissionMissing: true, watching: true, progress: writing, awaitingNames: 1) == .permissionMissing)
        #expect(icon(watching: true, progress: writing, awaitingNames: 1, busy: true) == .awaitingNames)
        #expect(icon(watching: true, progress: writing, busy: true) == .writing)
        #expect(icon(watching: true) == .watching)
        #expect(icon() == .idle)
    }

    @Test func artworkFollowsTheStageEvenWithoutAnEstimate() {
        #expect(icon(progress: running(.transcribing, elapsed: 0), busy: true) == .processing)
        #expect(icon(progress: running(.diarizing, elapsed: 0), busy: true) == .diarizing)
        #expect(icon(progress: running(.generatingProtocol, elapsed: 86), busy: true) == .writing)
        let unknown = ProcessingProgress(step: .generatingProtocol, percent: 40, remainingMinutes: nil, overdue: false)
        #expect(icon(progress: unknown) == .writing)
        #expect(icon(watching: true, busy: true) == .processing)
        let waiting = ProcessingEstimator().progress(.awaitingNames, audioSeconds: 600)
        #expect(icon(progress: waiting) == .idle)
        #expect(icon(progress: waiting, awaitingNames: 1) == .awaitingNames)
    }

    @Test func everyCatHasItsOwnTemplate() {
        #expect(MenuBarIcon.allCases.count == 8)
        #expect(icon().rawValue == "MenuIdleTemplate")
        #expect(icon(watching: true).rawValue == "MenuWatchingTemplate")
        #expect(icon(recording: true, watching: true).rawValue == "MenuRecordingTemplate")
        #expect(icon(permissionMissing: true).rawValue == "MenuPermissionMissingTemplate")
        #expect(icon(awaitingNames: 1).rawValue == "MenuAwaitingNamesTemplate")
        #expect(icon(busy: true).rawValue == "MenuProcessingTemplate")
        #expect(MenuBarIcon.diarizing.rawValue == "MenuDiarizingTemplate")
        #expect(MenuBarIcon.writing.rawValue == "MenuWritingTemplate")
    }

    @Test func voiceOverHearsStateAndActionWithoutPercent() {
        let writing = summary(running(.generatingProtocol, elapsed: 0))
        #expect(
            MenuBarIcon.accessibilityLabel(
                recording: false, permissionProblem: nil, watching: true, summary: writing)
                == "議事ねこ、議事録を作成中・残り約2分")
        let overlapping = summary(running(.transcribing, elapsed: 0), queued: 2, awaitingNames: 1)
        #expect(
            MenuBarIcon.accessibilityLabel(
                recording: true, permissionProblem: "マイクの許可が必要です", watching: true, summary: overlapping)
                == "議事ねこ、録音中、マイクの許可が必要です、話者の確認が必要です、文字起こし中　ほか2件待ち")
        let idle = summary(nil, busy: false)
        #expect(
            MenuBarIcon.accessibilityLabel(recording: false, permissionProblem: nil, watching: false, summary: idle)
                == "議事ねこ、待機中")
    }
}
