import Foundation
import Testing

@testable import MinutesCore

/// 前の版で保存したデータと、利用者が作ったテンプレートを、今の名前で読めるか。
@Suite struct FormerNamesTests {
    @Test(arguments: [
        ("SPEAKER_0", "話者1"), ("SPEAKER_7", "話者8"), ("R_SPEAKER_0", "相手側の話者1"), ("M_SPEAKER_2", "マイク側の話者3"),
        // 番号の呼び名でなければ、人の名前かもしれないので変えない。
        ("話者1", "話者1"), ("相手側の話者1", "相手側の話者1"), ("佐藤", "佐藤"), ("Me", "Me"), ("SPEAKER_", "SPEAKER_"),
        ("SPEAKER_99999", "SPEAKER_99999"), ("", ""),
    ])
    func labelsAreRenamed(former: String, expected: String) {
        #expect(SpeakerLabel.current(former) == expected)
    }

    @Test(arguments: [
        "話者1", "話者 12", "相手側の話者1", "マイク側の話者3", "自分", "相手側", "話者不明", "SPEAKER_0", "R_SPEAKER_1", "Me", "Remote",
        "UNKNOWN",
    ])
    func placeholdersAreNotPeople(label: String) {
        #expect(SpeakerLabel.isPlaceholder(label))
    }

    @Test(arguments: ["佐藤", "話者", "自分の担当", "相手側の佐藤", "Mei", "1"])
    func peopleAreNotPlaceholders(name: String) {
        #expect(!SpeakerLabel.isPlaceholder(name))
    }

    @Test func savedDiarizationIsRenamed() throws {
        let json = #"""
            {"turns":[{"start":0,"end":1,"speaker":"R_SPEAKER_0"},{"start":1,"end":2,"speaker":"M_SPEAKER_1"}],
             "speakingTimes":{"R_SPEAKER_0":1,"M_SPEAKER_1":1},"embeddings":{"R_SPEAKER_0":[1,0]}}
            """#
        let saved = try JSONDecoder().decode(Diarization.self, from: Data(json.utf8))
        #expect(
            saved
                == Diarization(
                    turns: [.init(start: 0, end: 1, speaker: "相手側の話者1"), .init(start: 1, end: 2, speaker: "マイク側の話者2")],
                    speakingTimes: ["相手側の話者1": 1, "マイク側の話者2": 1], embeddings: ["相手側の話者1": [1, 0]]))
        #expect(try JSONDecoder().decode(Diarization.self, from: JSONEncoder().encode(saved)) == saved)
    }

    @Test func savedNamingIsRenamedButNamesAreKept() throws {
        let request = try JSONDecoder().decode(
            NamingRequest.self,
            from: Data(
                #"""
                {"jobID":"A83B3AFE-1234-4321-ABCD-0123456789AB","labels":["M_SPEAKER_0","R_SPEAKER_0"],
                 "matches":{"M_SPEAKER_0":{"assignedName":"M_SPEAKER_0","topCandidates":[],"isMatched":false},
                            "R_SPEAKER_0":{"assignedName":"佐藤","topCandidates":[],"isMatched":true}},
                 "speakingTimes":{"M_SPEAKER_0":3,"R_SPEAKER_0":5},"suggestedExclusions":["M_SPEAKER_0"]}
                """#.utf8))
        #expect(request.labels == ["マイク側の話者1", "相手側の話者1"])
        #expect(request.automaticNames == ["マイク側の話者1": "マイク側の話者1", "相手側の話者1": "佐藤"])
        #expect(request.speakingTimes == ["マイク側の話者1": 3, "相手側の話者1": 5])
        #expect(request.suggestedExclusions == ["マイク側の話者1"])

        let decision = try JSONDecoder().decode(
            NamingDecision.self,
            from: Data(
                #"{"names":{"SPEAKER_0":"SPEAKER_0","SPEAKER_1":"原"},"confirmedByUser":true,"excluded":["SPEAKER_1"]}"#
                    .utf8))
        #expect(decision.names == ["話者1": "話者1", "話者2": "原"])
        #expect(decision.excluded == ["話者2"])
    }

    @Test func savedStageAndTracksAreRead() throws {
        func decode<Value: Decodable>(_ type: Value.Type, _ json: String) throws -> Value {
            try JSONDecoder().decode(type, from: Data(json.utf8))
        }
        #expect(
            try decode(JobState.self, #"{"failed":{"stage":"generatingProtocol","reason":"x"}}"#)
                == .failed(stage: .generatingMinutes, reason: "x"))
        #expect(
            try decode([UsableTracks].self, #"["both","microphoneExcluded","appOnly","micOnly","neither"]"#)
                == [.bothSides, .microphoneExcluded, .otherSideOnly, .microphoneOnly, .unusable])
        #expect(throws: DecodingError.self) { try decode([JobStage].self, #"["unknown"]"#) }
        #expect(throws: DecodingError.self) { try decode([UsableTracks].self, #"["unknown"]"#) }
        #expect(JobStage(saved: "echoCancelling") == nil)
    }

    @Test func formerTemplateFieldsAreFilled() {
        let start = Date(timeIntervalSince1970: 1_796_895_000)  // 2026-12-10 09:30 UTC
        func system(_ template: String) -> String {
            PromptBuilder.build(
                template: template, language: "Japanese", meetingStart: start, transcript: "",
                timeZone: TimeZone(identifier: "UTC")!
            ).system
        }
        let former = system("{LANGUAGE} {MEETING_DATE} {MEETING_TIME}")
        #expect(former.hasSuffix("Japanese 2026-12-10 09:30"))
        #expect(former == system("{言語} {会議日} {開始時刻}"))
    }
}
