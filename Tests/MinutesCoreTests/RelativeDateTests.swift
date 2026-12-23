import Foundation
import Testing

@testable import MinutesCore

@Suite struct RelativeDateTests {
    private func resolve(_ text: String, _ date: String? = "2026-12-08") -> RelativeDateResolver {
        RelativeDateResolver(transcript: text, day: date)
    }

    @Test func differentWeeksDoNotCompete() {
        let input = "金曜、来週の金曜日、今週木曜、来週の水曜、来週月曜、来週金曜"
        let d = resolve(input)
        #expect(d.annotated == "金曜【D01】、来週の金曜日【D02】、今週木曜【D03】、来週の水曜【D04】、来週月曜【D05】、来週金曜【D02】")
        let result = d.validate("初稿は来週金曜【D02】まで。\n| 初稿 | 石井 | 来週の金曜（2026-12-11） | 高 |")
        #expect(result == "初稿は来週金曜（2026-12-18）まで。\n| 初稿 | 石井 | 来週の金曜（2026-12-18） | 高 |")
        #expect(d.validate("今週の木曜、来週水曜、来週月曜") == "今週の木曜（2026-12-10）、来週水曜（2026-12-16）、来週月曜（2026-12-14）")
        #expect(d.validate(result) == result)
    }

    @Test(arguments: ["2026-12-03", "2026-12-04"])
    func weekEndsOnSunday(date: String) {
        let d = resolve("今週中に確認。来週中まで", date)
        for text in ["今週中（2026-12-03）", "今週中（2026-12-04から2026-12-10まで）", "今週中【D01】", "今週中"] {
            #expect(d.validate(text) == "今週中（2026-12-06まで）")
        }
        #expect(d.validate("来週中まで") == "来週中（2026-12-13）まで")
    }

    @Test func ordinalAndBareWeekday() {
        let d = resolve("1月の第2水曜は研修。水曜までに発行。来週の水曜日に確認。", "2026-12-07")
        #expect(d.validate("水曜まで（2027-01-13）") == "水曜（2026-12-09）まで")
        #expect(d.validate("1月の第2水曜【D01】") == "1月の第2水曜（2027-01-13）")
        #expect(d.validate("来週水曜（2026-12-17）") == "来週水曜（2026-12-16）")
        #expect(resolve("来週の水曜", "2026-12-10").validate("来週の水曜（2026-12-15）") == "来週の水曜（2026-12-16）")
    }

    @Test func calendarBoundaries() {
        let date = resolve("月末、来月末、来週月曜日、再来週の金曜、来月の2日、1月第３金曜、年内", "2026-12-31")
        #expect(date.validate("月末、来月末、来週月曜") == "月末（2026-12-31）、来月末（2027-01-31）、来週月曜（2027-01-04）")
        #expect(date.validate("再来週金曜、来月2日、年内") == "再来週金曜（2027-01-15）、来月2日（2027-01-02）、年内（2026-12-31まで）")
        #expect(date.validate("1月の第三金曜日") == "1月の第三金曜日（2027-01-15）")
        let leap = resolve("今日、明日、あさって、今月末", "2024-02-28")
        #expect(leap.validate("今日、明日、明後日、今月末") == "今日（2024-02-28）、明日（2024-02-29）、明後日（2024-03-01）、今月末（2024-02-29）")
        #expect(resolve("今週中、日曜", "2026-12-06").validate("今週中、日曜") == "今週中（2026-12-06まで）、日曜（2026-12-13）")
    }

    @Test func uncertainOrUnknown() {
        let ambiguous = "次回まで。先週の水曜。来週前半。今週中頃。先月末。毎週月曜。第3水曜。12月末。来月の31日。"
        #expect(resolve(ambiguous, "2026-01-30").annotated == ambiguous)
        let d = resolve("来週の金曜まで", nil)
        #expect(d.annotated == "来週の金曜まで")
        #expect(d.validate("来週金曜（2026-12-11）まで") == "来週金曜まで")
        #expect(resolve("明日", "2026-02-29").annotated == "明日")
    }

    @Test func missingOrConflictingEvidence() {
        let d = resolve("来週金曜と来週木曜。12月25日までに。")
        #expect(d.validate("来週木曜【D02】") == "来週木曜（2026-12-17）")
        #expect(d.validate("来週木曜【D01】") == "来週木曜（要確認）")
        #expect(d.validate("来週金曜【D98】") == "来週金曜（要確認）")
        #expect(d.validate("| 期限 | 2026-12-11 |") == "| 期限 | 要確認 |")
        #expect(d.validate("12月25日まで") == "12月25日まで")
        #expect(d.validate("**日付:** 2026-12-09") == "**日付:** 2026-12-08")
        #expect(d.validate("未定") == "未定")
    }

    @Test func conflictingDeadlineAndCorrection() {
        let d = resolve("申請は来週水曜。確認は今週金曜。")
        let text = "申請は今週金曜です。\n| タスク | 担当 | 期限 | 優先度 |\n| 申請 | 私 | 来週水曜 | 高 |"
        #expect(d.validate(text).contains("| 申請 | 私 | 要確認（期限の記載が不一致） | 高 |"))
        let corrected = resolve("来週金曜ではなく来週木曜まで。")
        #expect(corrected.validate("来週金曜") == "来週金曜（要確認）")
        #expect(corrected.validate("来週木曜【D01】") == "来週木曜（2026-12-17）")
        #expect(corrected.validate("【D01】") == "要確認")
    }

    @Test func exactExplicitDateAndUnrelatedNumbers() {
        let d = resolve("来週の金曜（12月11日）と11月2日。2027-11-03に再確認。")
        #expect(d.annotated == "来週の金曜（12月11日）と11月2日。2027-11-03に再確認。")
        #expect(d.validate("11月2日、2027年11月3日、1月2日、2026-11-03") == "11月2日、2027年11月3日、要確認、要確認")
        #expect(d.validate("納品は来週の金曜（12月11日）") == "納品は来週の金曜（12月11日）")
        #expect(d.validate("比率は1/2。https://example.org/2026-12-01") == "比率は1/2。https://example.org/2026-12-01")
    }

    @Test func labelsAndNamespace() {
        let d = resolve("[00:03] 明日: 資料【D01】を来週金曜までに。")
        #expect(d.annotated == "[00:03] 明日: 資料【D01】を来週金曜【DD01】までに。")
        #expect(d.validate("資料【D01】を来週金曜【DD01】まで") == "資料【D01】を来週金曜（2026-12-18）まで")
        #expect(d.validate("【DD01】") == "来週金曜（2026-12-18）")
    }

    @Test func differentIdentifiersCanAgreeOnlyOnTheSameDay() {
        let d = resolve("今週の金曜。金曜まで。来週金曜も。")
        #expect(d.validate("金曜【D01】") == "金曜（2026-12-11）")
        #expect(d.validate("金曜【D03】") == "金曜（要確認）")
        #expect(d.validate("来週金曜【D01】") == "来週金曜（要確認）")
    }

    @Test func explicitDateWithRelativeReference() {
        let d = resolve("来月の2日、つまり1月2日から。来週の金曜までに連絡。前回は2026年1月2日。")
        #expect(d.validate("配布開始日は1月2日【D01】に決定した。") == "配布開始日は1月2日に決定した。")
        #expect(d.validate("1月2日【D02】") == "1月2日（要確認）")
        #expect(d.validate("2026年1月2日【D01】") == "2026年1月2日（要確認）")
        #expect(d.validate("1月3日【D01】") == "要確認")
        #expect(d.validate("1月2日【D99】") == "1月2日（要確認）")
    }
}
