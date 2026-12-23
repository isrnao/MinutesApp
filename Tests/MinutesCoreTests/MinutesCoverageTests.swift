import Foundation
import Testing

@testable import MinutesCore

@Suite struct MinutesCoverageTests {
    private let base = "## 決定事項\n- 企画承認\n\n## タスク\n| タスク | 担当 | 期限 | 優先度 |\n|---|---|---|---|"
    private func render(_ source: String, extra: String = "") -> String {
        RelativeDateResolver(transcript: source, day: "2026-12-08").complete(base + extra)
    }

    @Test func clearMeetingInClosing() {
        let source = "[01:45] 甲: 次回は来週の月曜、同じ時間でお願いします。では終了します。"
        let result = render(source)
        #expect(result.contains("## 決定事項\n- 次回会議は来週の月曜（2026-12-14）、同じ時間。"))
        #expect(!result.contains("要確認"))
        #expect(!result.contains("【D"))
        #expect(RelativeDateResolver(transcript: source, day: "2026-12-08").complete(result) == result)
        #expect(render("次回の定例は来週の火曜、同じ15時半からでお願いします。").contains("次回会議は来週の火曜（2026-12-15）、同じ15時半。"))
    }

    @Test(arguments: [
        "次回は金曜です？", "次回は金曜が候補です。", "次回は金曜です。やっぱり延期します。",
        "次回は金曜です。次回は土曜です。", "次回は金曜です。12月16日に変更。", "仮に次回は金曜です。",
    ])
    func noAutomaticDecision(_ source: String) {
        let result = render(source)
        #expect(!result.contains("- 次回会議は"))
        #expect(result.contains("要確認"))
    }

    @Test func sameDateInTaskDoesNotReplaceMeeting() {
        let source = "申請は来週月曜までに。次回は来週月曜です。"
        let result = render(source, extra: "\n| 申請 | 甲 | 来週月曜 | 高 |")
        #expect(result.components(separatedBy: "2026-12-14").count == 3)
        #expect(!result.contains("要確認"))
    }

    @Test func deadlineMissingFromTableOnly() {
        let source = "[01:02:03] 甲: 初稿はあさってにはお出しできます。明後日までに出します。"
        let result = render(source, extra: "\n## 未決事項・持ち越し\n初稿は明後日。")
        #expect(result.contains("## 要確認\n- 期限の発言 [01:02:03]「あさって」"))
        #expect(result.components(separatedBy: "期限の発言").count == 2)
        #expect(!result.contains("| 初稿 |"))
        #expect(!render(source, extra: "\n| 初稿 | 不明 | 明後日 | 高 |").contains("要確認"))
    }

    @Test func unrelatedOrIncomplete() {
        #expect(render("今日の雪は大変。次回までに考えます。来週金曜ではなく未定。") == base)
        let d = RelativeDateResolver(transcript: "次回は金曜です。", day: nil)
        #expect(d.complete(base) == base)
        #expect(RelativeDateResolver(transcript: "次回は金曜です。", day: "2026-12-08").complete("") == "")
    }
    @Test func spokenWeekdayConflict() {
        let source = "次回は12月18日の木曜14時。資料は12月18日の金曜日。次は2027年1月13日の火曜。"
        let d = RelativeDateResolver(transcript: source, day: "2026-12-04")
        let body = d.complete(source)
        #expect(body == "次回は12月18日の木曜（要確認・2026年なら金曜）14時。資料は12月18日の金曜日。次は2027年1月13日の火曜（要確認・暦では水曜）。")
        #expect(d.complete(body) == body)
        #expect(RelativeDateResolver(transcript: source, day: nil).complete(source) == source)
    }

    @Test func unrelatedDateInSameSentence() {
        let result = render("公開は1月20日。次回は来週の木曜です。", extra: "\n公開日は1月20日で、次回会議も決定。次回会議は来週の木曜。")
        #expect(!result.contains("要確認"))
    }
}
