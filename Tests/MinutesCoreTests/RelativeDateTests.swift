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

    // MARK: - 曜日だけの表現

    private let habit =
        "[00:41] 甲: 今は週に2回、火曜日と木曜日の朝に実施しています。これは年内で終えて、年明けからは週に1回の定例にしたいです。"
    private let candidate = "[01:05] 甲: 水曜日に空いている方がいれば、水曜日に実施できればと思っています。"

    @Test func habitAndCandidateAreNotDates() {
        let d = resolve(habit + "\n" + candidate)
        #expect(d.references.keys.sorted() == ["年内"])
        for text in ["現在、週2回（火曜日と木曜日の朝）で会議を実施している。", "火曜日と木曜日の朝に実施している。", "水曜日に実施したい。"] {
            #expect(d.validate(text) == text)
        }
        #expect(d.validate("年内で終了する。") == "年内（2026-12-31まで）で終了する。")
        // モデルが番号や日付を勝手に添えた場合。
        #expect(
            d.validate("週2回（火曜日（2026-12-15）と木曜日（2026-12-10）の朝）で実施している。") == "週2回（火曜日と木曜日の朝）で実施している。")
        #expect(d.validate("火曜日【D01】と木曜日【D02】の朝に実施している。") == "火曜日と木曜日の朝に実施している。")
        #expect(d.validate("次回会議は、水曜日（2026-12-09）に実施を検討する。") == "次回会議は、水曜日（要確認）に実施を検討する。")
        #expect(d.validate("水曜日【D03】に実施したい。") == "水曜日（要確認）に実施したい。")
        #expect(!d.complete("## 決定事項\n- 水曜日に実施する。\n\n## タスク\n").contains("2026-12-09"))
    }

    @Test(arguments: [
        "毎週、金曜に共有します。", "週1回、金曜までに報告します。", "隔週で金曜に集まります。", "定例は金曜にしましょう。",
        "月・水・金曜に出社します。", "月曜から金曜まで営業しています。", "金曜の朝に共有しています。", "年明けからは金曜に実施します。",
        "来月から、金曜でお願いします。", "4月以降は金曜にします。", "次回以降は金曜でお願いします。", "金曜に送りました。",
        "金曜はどうですか。", "金曜に実施したいと思います。", "金曜は混みます。", "金曜ごとに確認します。", "基本は金曜です。",
        "金曜か木曜で考えます。", "金曜でも木曜でもいいです。", "金曜の15時から集まっています。", "金曜に送ってます。", "先月から金曜に実施しています。",
        "打ち合わせは金曜にやっています。", "会議は毎週金曜です。", "金曜は休みです。", "金曜の件です。", "金曜が多いです。",
        "金曜に出した資料です。", "金曜に見た画面です。", "金曜に出してもらった資料です。", "金曜にお願いした件です。", "金曜に会議がありました。",
        "金曜に決めたいです。", "金曜に集まれたらと思います。", "金曜に空いている方はいますか。",
    ])
    func weekdayWithoutParticularDay(_ text: String) {
        #expect(resolve(text).annotated == text)
    }

    @Test(arguments: [
        "金曜までに出します。", "次回は金曜でお願いします。", "次回の定例は金曜です。", "定例の資料は金曜までに共有します。",
        "毎週やっていますが、次回は金曜です。", "4月から使う資料を金曜までに出します。", "期限は金曜でいいですか。", "リリースは金曜にしましょう。",
        "金曜リリースで。", "金曜に送ります。", "金曜の午後に伺います。", "はい、金曜です。",
        "金曜中に送ります。", "金曜いっぱいで仕上げます。", "金曜を目処に進めます。", "金曜が締め切りです。", "金曜を期限にしましょう。",
        "公開日は金曜です。", "納品日は金曜になりました。", "提出は金曜ですか。", "見積書は金曜でお願いします。", "次は金曜です。",
        "次の打ち合わせは金曜にしましょう。", "次回は、えっと、金曜でどうでしょう。", "金曜の15時に集まりましょう。", "金曜15時からでお願いします。",
        "金曜の朝イチで送ります。", "金曜の会議で報告します。", "金曜の定例で報告します。", "金曜に入稿してください。", "金曜に見積もりをもらえますか。",
        "金曜に集まっていただければと思います。", "金曜に提出いたします。", "金曜に計画を立てます。", "金曜、送ります。", "金曜に、改めて送ります。",
        "金曜に出せると思います。", "金曜に出せそうです。", "金曜に公開予定です。", "金曜には完了している予定です。", "金曜から始めます。", "じゃあ金曜で。",
        "金曜で大丈夫です。", "金曜に出すね。", "金曜締めです。",
    ])
    func weekdayForParticularDay(_ text: String) {
        #expect(resolve(text).annotated == text.replacingOccurrences(of: "金曜", with: "金曜【D01】"))
    }

    /// 次回日程の候補が複数あるときは、どちらにも番号を付ける（議事録の側で確認を促すため）。
    @Test func alternativesForTheNextMeetingKeepReferences() {
        #expect(resolve("次回は木曜か金曜でお願いします。").references.keys.sorted() == ["木曜", "金曜"])
        #expect(resolve("次回は木曜か金曜でお願いします。").complete("## 決定事項\n- なし\n\n## タスク\n").contains("確認"))
    }

    @Test func sameWeekdayForHabitAndDeadline() {
        let d = resolve("毎週、水曜に集まっています。資料は水曜までに出します。")
        #expect(d.validate("毎週、水曜に集まっている。") == "毎週、水曜に集まっている。")
        #expect(d.validate("水曜に集まる。") == "水曜に集まる。")
        #expect(d.validate("水曜（2026-12-09）に集まる。") == "水曜（要確認）に集まる。")
        #expect(d.validate("資料は水曜までに出す。") == "資料は水曜（2026-12-09）までに出す。")
        #expect(d.validate("| 定例の資料 | 甲 | 水曜 | 高 |") == "| 定例の資料 | 甲 | 水曜（2026-12-09） | 高 |")
    }

    /// 架空会議（eval/fixtures）にある曜日だけの表現の全 6 行。どれも期限か予定なので、番号が外れてはいけない。
    @Test(arguments: [
        ("[00:32] Me: じゃあ明日修正して、リリースは木曜にしましょう。", "木曜【D02】に"),
        ("[00:36] Remote: 了解です。木曜リリースで。", "木曜【D01】リリース"),
        ("[01:47] 木村: わかりました、金曜までに連絡します。", "金曜【D01】まで"),
        ("[01:00] Me: アカウント発行は水曜までにお願いできますか。", "水曜【D01】まで"),
        ("[01:04] SPEAKER_01: 水曜までに発行して、ログインの確認まで済ませます。", "水曜【D01】まで"),
        ("[01:12] 原: わかりました。見積書は金曜までに送ります。", "金曜【D01】まで"),
    ])
    func fixturesKeepBareWeekdays(_ line: String, _ expected: String) {
        let d = resolve(line)
        #expect(d.annotated.contains(expected))
        #expect(d.undated.isEmpty)
    }
}
