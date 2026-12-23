import CryptoKit
import Foundation
import Testing

@testable import MinutesCore

@Suite struct PromptContextTests {
    @Test func matchesOriginalDateProxy() throws {
        // 旧中継が返す表のUTF-8から計算した値。改行や並び順も比較する。
        let expected = [
            "2026-12-07": "5200ed31fd78862f47478195862b5ed62ec41273b6a5e93708bb63eee831ae70",
            "2026-12-10": "652e55a52390d9b5cee3af73a62358b96489b53292190e24a967c2471e8974d7",
            "2026-12-28": "c3a733c1ab3dcf68b2cdd075c6aadf6a6891f93d8e5e1a80f78f556c5c451ddf",
            "2024-02-29": "901fe1f01c98c4d94960dfc370c0fe6e33385566708ba4636f095c799399008e",
            "2025-01-01": "3b70114be3e25afb02eaec507e5f4d669721646078e1fb0fd9ec3b4f07beab99",
            "2026-11-01": "539a19f1c8f7825d82c23329e4a66ef1c1c663ea8636d1454ceea2ca84a212e2",
        ]
        for (date, hash) in expected {
            let system = "Meeting metadata:\nDate: \(date)\nTime: 10:30"
            let actual = PromptContext.augment(Prompt(system: system, user: "短い会議"))
            #expect(actual.system.hasSuffix(system))
            let bytes = Data(actual.system.dropLast(system.count).utf8)
            #expect(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == hash)
        }
    }

    @Test func missingSpeakersAndDateBoundaries() {
        let unlabeled = "[00:03] 本文\n"
        let labeled = "[1:00:02] 甲: はい\n"
        func check(_ text: String, _ system: String = "Unknown") -> String {
            PromptContext.augment(Prompt(system: system, user: text)).system
        }
        #expect(check(String(repeating: unlabeled, count: 4)) == "Unknown")
        #expect(
            check(String(repeating: unlabeled, count: 5)) == "Unknown"
                + "\n\n注意: この文字起こしには話者名が付いていない（話者を区別できなかった）。参加者と担当者は、発言の中に名前が出てくる場合だけ書き、それ以外は「不明」と書く。SPEAKER_0・Me・Remote などのラベルを自分で付けない。"
        )
        #expect(check(labeled + String(repeating: unlabeled, count: 9)) == "Unknown")
        #expect(check(labeled + String(repeating: unlabeled, count: 10)).contains("不明"))
        #expect(check(String(repeating: unlabeled, count: 6), "Date: 2025-02-29") == "Date: 2025-02-29")
    }
}
