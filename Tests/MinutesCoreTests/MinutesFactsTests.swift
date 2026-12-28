import Foundation
import Testing

@testable import MinutesCore

@Suite struct MinutesFactsTests {
    // MARK: 参加者

    private let named = """
        [00:02] 木村: おはようございます。小川さんと中島さんは欠席です。
        [00:17] 石井: おはようございます。
        [00:30] 木村: 西田さんに確認します。
        [1:02:03] 原田: 了解です。
        """
    private let numbered = """
        [00:00] SPEAKER_0: 大野さん、お願いできますか。
        [00:04] SPEAKER_1: わかりました。
        [00:09] SPEAKER_10: よろしくお願いします。
        """

    private func minutes(_ participants: String) -> String {
        "# 議事録 - 定例\n\n## 概要\n小川さんの件。\n\n## 参加者\n\(participants)\n\n## 決定事項\n- 小川さんに連絡する\n"
    }

    private func rewrite(_ participants: String, _ transcript: String) -> String {
        MinutesFacts.replacingParticipants(in: minutes(participants), transcript: transcript)
    }

    @Test(arguments: [
        "- 木村\n- 石井\n- SPEAKER_0",
        "- 木村\n- 石井\n- 原田\n- 小川\n- 中島\n- 西田\n- 松本\n- 上田\n- 岡本",
        "木村、石井、小川",
        "- 木村さん\n\n- 小川（木村）\n- 石井（SPEAKER_0）",
        "- 木村（石井）",
        "- 不明",
    ])
    func participantsComeFromLineLabels(written: String) {
        #expect(rewrite(written, named) == minutes("- 木村\n- 石井\n- 原田"))
    }

    @Test func annotationsAreKept() {
        #expect(
            rewrite("- 佐藤\n* **大野**（SPEAKER_1）\n- SPEAKER_1\n- SPEAKER_0", numbered)
                == minutes("- SPEAKER_0\n- **大野**（SPEAKER_1）\n- SPEAKER_10"))
        #expect(rewrite("- SPEAKER_1 (大野)", numbered) == minutes("- SPEAKER_0\n- SPEAKER_1 (大野)\n- SPEAKER_10"))
        #expect(rewrite("- 木村（司会）", named) == minutes("- 木村（司会）\n- 石井\n- 原田"))
    }

    @Test(arguments: [
        "- 大野（SPEAKER_1）\n- 佐藤（SPEAKER_1）",
        "- 大野（SPEAKER_1）\n- 大野（SPEAKER_0）",
        "- SPEAKER_1（大野、佐藤）",
        "- SPEAKER_1（SPEAKER_0）",
        "- 大野（SPEAKER_1、SPEAKER_0）",
        "- 大野（SPEAKER_2）",
    ])
    func doubtfulAnnotationsFallBackToLabels(written: String) {
        #expect(rewrite(written, numbered) == minutes("- SPEAKER_0\n- SPEAKER_1\n- SPEAKER_10"))
    }

    /// 「大森」「森田」の行を、ラベル「森」の行と取り違えない。
    @Test func labelInsideAnotherNameDoesNotMatch() {
        let text = "[00:02] Me: 森さん、大森さんは。\n[00:12] 森: 欠席です。\n[00:14] SPEAKER_01: はい。"
        #expect(
            rewrite("- Me（録音した本人）\n- 大森（営業）\n- 森田", text)
                == minutes("- Me（録音した本人）\n- 森\n- SPEAKER_01"))
    }

    @Test(arguments: [
        "[00:01] おはようございます。\n[00:03] 結論: 延期です。\n[00:05] はい。\n[00:07] 次です。\n[00:09] 以上。",
        "[00:01] おはようございます。\n[00:03] 結論: 延期です。\n[00:05] はい。",
        "架空の発言", "",
    ])
    func transcriptWithoutLabelsChangesNothing(transcript: String) {
        #expect(rewrite("- 木村", transcript) == minutes("- 木村"))
    }

    @Test(arguments: [
        "# 議事録 - 定例\n\n## 出席者\n- 小川\n", "```\n## 参加者\n- 小川\n```\n", "## 参加者一覧\n- 小川", "",
    ])
    func outputWithoutSectionIsKept(text: String) {
        #expect(MinutesFacts.replacingParticipants(in: text, transcript: named) == text)
    }

    @Test func surroundingsOfSectionAreKept() {
        func rewrite(_ text: String) -> String { MinutesFacts.replacingParticipants(in: text, transcript: named) }
        let list = "- 木村\n- 石井\n- 原田"
        #expect(rewrite("## 参加者\n\n- 小川\n\n\n### 議題\n本文\n") == "## 参加者\n\n\(list)\n\n\n### 議題\n本文\n")
        #expect(rewrite("## 参加者\n- 小川\n\n---\n後ろ") == "## 参加者\n\(list)\n\n---\n後ろ")
        #expect(rewrite("## 参加者\n\n## 概要") == "## 参加者\n\(list)\n\n## 概要")
        #expect(rewrite("## 参加者") == "## 参加者\n\(list)")
    }

    // MARK: 会議名

    @Test(arguments: [
        ("会議への参加 | 販促物の日次確認", "販促物の日次確認"),
        ("会議への参加 | 販促物の日次確認 | Microsoft Teams", "販促物の日次確認"),
        ("年始キャンペーンの店頭販促物の見積もりと納期の確認について", "年始キャンペーンの店頭販促物の見積もりと納期の確認について"),
        ("週次定例", "週次定例"), ("12月定例", "12月定例"), ("  開発　定例 \n", "開発 定例"),
        ("Weekly Sync - Zoom", "Weekly Sync"), ("Zoom活用の勉強会", "Zoom活用の勉強会"),
        ("2026年度予算の確認", "2026年度予算の確認"), ("録音機能の改善", "録音機能の改善"),
    ])
    func specificTitles(raw: String, expected: String) {
        #expect(MinutesFacts.specificTitle(raw) == expected)
    }

    @Test(arguments: [
        "", "  ", "---", "Microsoft Teams Call", "Zoom Call", "Slack Call", "Google Chrome Call",
        "- example-team - Slack", "general (チャンネル) - example-team - Slack", "Microsoft Teams", "Slack", "zoom.us",
        "Zoom Meeting", "Zoom ミーティング", "zoom share toolbar window", "石井のZoomミーティング",
        "会議への参加", "会議への参加 | Microsoft Teams", "会議への参加 | 会議", "チャット | 木村", "Chat | 木村",
        "予定表 | 予定表", "会議", "定例", "Meeting with 木村", "木村 さんとの会議",
        "meeting", "01_poc_kickoff", "20261210_0930_microsoft_teams_call_ab12cd34", "20261210_0930_週次定例_ab12cd34",
        "週次定例.m4a", "新規録音 12", "録音 2026-12-10", "New Recording 3",
    ])
    func generalTitlesAreNotUsed(raw: String) {
        #expect(MinutesFacts.specificTitle(raw) == nil)
    }

    @Test func onlyTheFirstMinutesHeadingIsReplaced() {
        let title = "会議への参加 | 販促物の日次確認"
        func replace(_ text: String, _ title: String?) -> String { MinutesFacts.replacingTitle(in: text, with: title) }
        let text = "# 議事録 - 販促物の進み具合と納期について\n本文\n# 議事録 - 別\n"
        #expect(replace(text, title) == "# 議事録 - 販促物の日次確認\n本文\n# 議事録 - 別\n")
        #expect(replace(text, "Microsoft Teams Call") == text)
        #expect(replace(text, nil) == text)
        for other in ["# Weekly\n# 議事録 - 別", "## 概要\n# 議事録 - 別", "本文だけ", ""] {
            #expect(replace(other, title) == other)
        }
    }

    @Test(arguments: ["販促物の納期確認", "不明点の確認", "定例", "PoC", "会議室の予約方法"])
    func generatedTitleIsKept(title: String) {
        let text = "\n# 議事録 - \(title) \n## 議題と議論内容\n### 別の話題"
        #expect(MinutesFacts.title(in: text) == title)
        #expect(MinutesFacts.fillingTitle(in: text) == text)
    }

    @Test(arguments: ["不明", "不明（発言なし）", "[会議名]", "会議", "無題", "---", ""])
    func missingGeneratedTitleIsFilledFromTheFirstTopic(title: String) {
        func minutes(_ title: String, _ topic: String) -> String {
            "# 議事録 - \(title)\n## 議題と議論内容\n### [議題]\n### \(topic)\n本文\n### 次の話題"
        }
        for topic in ["実装状況の報告", "1. 実装状況の報告", "議題2：実装状況の報告"] {
            let text = minutes(title, topic)
            #expect(MinutesFacts.title(in: text) == nil)
            #expect(MinutesFacts.fillingTitle(in: text) == minutes("実装状況の報告", topic))
        }
        let noTopic = "# 議事録 - \(title)\n## 概要\n本文"
        #expect(MinutesFacts.fillingTitle(in: noTopic) == noTopic)
    }

    @Test func otherHeadingsAreNotTreatedAsATitle() {
        for text in ["# 議事録\n### 話題", "# 別の見出し\n# 議事録 - 不明\n### 話題", ""] {
            #expect(MinutesFacts.title(in: text) == nil)
            #expect(MinutesFacts.fillingTitle(in: text) == text)
        }
    }

    @Test func longGeneratedTitleFitsInAFileName() {
        let name = OutputNaming.basename(
            generatedTitle: String(repeating: "議", count: 300), start: .now, id: UUID(), timeZone: .autoupdatingCurrent)
        #expect((name + "_recording.marker").utf8.count < 255)
    }
}
