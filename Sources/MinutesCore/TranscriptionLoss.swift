/// 文字起こしできなかった所。1 本の音声の全部か、その一部。
package enum TranscriptionLoss: Sendable, Equatable {
    case whole(Track)
    /// 範囲は会議の頭からの秒。
    case part(Track, [Range<Double>])

    package var warning: MeetingWarning {
        switch self {
        case .whole(.remote): .otherSideNotTranscribed
        case .whole(.local): .microphoneNotTranscribed
        case .whole(.single): .audioNotTranscribed
        case .part(.remote, _): .otherSidePartlyTranscribed
        case .part(.local, _): .microphonePartlyTranscribed
        case .part(.single, _): .audioPartlyTranscribed
        }
    }

    /// 文字起こしの先頭に置く注記。
    package var transcriptNote: String {
        switch self {
        case .whole(let track):
            return "※ 文字起こしの注記: \(track.audioName)を文字起こしできませんでした。この側の発言は入っていません。"
        case .part(let track, let ranges):
            let times = ranges.map {
                "\(TranscriptSegment.clock($0.lowerBound))〜\(TranscriptSegment.clock($0.upperBound))"
            }
            return "※ 文字起こしの注記: \(track.audioName)のうち、\(times.joined(separator: "、")) を文字起こしできませんでした。"
        }
    }
}

extension Track {
    fileprivate var audioName: String {
        switch self {
        case .remote: "相手側の音声"
        case .local: "マイクの音声"
        case .single: "音声"
        }
    }
}
