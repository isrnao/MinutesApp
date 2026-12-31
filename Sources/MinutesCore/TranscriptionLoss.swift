/// 文字起こしできなかった所。1 本の音声の全部か、その一部。
package enum TranscriptionLoss: Sendable, Equatable {
    case whole(Track)
    /// 範囲は会議の頭からの秒。
    case part(Track, [Range<Double>])

    /// 処理の記録に残す警告。
    package var warning: String {
        switch self {
        case .whole(let track): "Transcription of the \(track.rawValue) track failed"
        case .part(let track, _): "Part of the \(track.rawValue) track could not be transcribed"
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

    /// 警告のうち、件数だけでなくメニューに出す文。
    package static func menuMessages(in warnings: [String]) -> [String] {
        Track.allCases.compactMap { track in
            if warnings.contains(whole(track).warning) { return "\(track.audioName)を文字起こしできませんでした" }
            if warnings.contains(part(track, []).warning) { return "\(track.audioName)の一部を文字起こしできませんでした" }
            return nil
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
