import Foundation
import MinutesCore

/// 16kHz への変換結果。出力待ちと失敗を分ける。
enum ConvertedAudio: Equatable {
    case samples([Float])
    /// 変換器が次の入力を待っている。時刻は進めない。
    case waiting
    /// 変換に失敗した。`frames` は 16kHz での見込みの長さ。
    case failed(frames: Int)

    static func outputFrames(inputFrames: Int, inputRate: Double) -> Int {
        guard inputFrames > 0, inputRate > 0 else { return 0 }
        return max(0, Int((Double(inputFrames) / inputRate * Double(ModelAudio.sampleRate)).rounded()))
    }
}
