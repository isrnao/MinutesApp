import Accelerate
import CLocalVQE
import Foundation
import MinutesCore

package enum EchoCancellerError: Error, Sendable, Equatable {
    case modelLoadFailed
    case cancelled
    case processingFailed(Int32)
}

/// LocalVQE で、マイクの音声から相手の声（エコー）を除く。
/// 元の録音のファイルは変えない。除去した音声は、文字起こしと話者分離にだけ使う。
package enum EchoCanceller {
    /// - Parameters:
    ///   - referenceLead: マイク − 相手側（秒）。正なら相手側の先頭を飛ばし、負なら参照の先頭に 0 を足してそろえる。
    ///   - threads: スレッド数。0 は LocalVQE の自動。
    /// - Returns: 除去した音声と、1 秒ごとの効き目。
    package static func cancel(
        mic: [Float], reference: [Float], referenceLead: Double, modelPath: String,
        threads: Int = Tuning.echoThreads
    ) throws(EchoCancellerError) -> (samples: [Float], windows: [EchoReduction]) {
        let context = makeContext(modelPath: modelPath, threads: threads)
        guard context != 0 else { throw .modelLoadFailed }
        defer { localvqe_free(context) }
        let hop = Int(localvqe_hop_length(context))
        guard hop > 0 else { throw .modelLoadFailed }

        let lead = Int((referenceLead * Double(ModelAudio.sampleRate)).rounded())
        // 参照全体のコピーを作らず、読み取り位置だけをずらす。
        var output: [Float] = []
        output.reserveCapacity(mic.count)
        var micHop = [Float](repeating: 0, count: hop)
        var refHop = [Float](repeating: 0, count: hop)
        var outHop = [Float](repeating: 0, count: hop)
        func process(at start: Int?) throws(EchoCancellerError) {
            guard !Task.isCancelled else { throw .cancelled }
            // nil なら無音を渡す。
            fill(&micHop, from: mic, start: start ?? mic.count)
            fill(&refHop, from: reference, start: start.map { $0 + lead } ?? reference.count)
            let code = localvqe_process_frame_f32(context, micHop, refHop, Int32(hop), &outHop)
            guard code == 0 else { throw .processingFailed(code) }
        }

        // 除去は、相手の声を聞きながら遅れと響きを覚える。覚える前の数秒に相手の声が残るので、
        // 相手が話し始めた所を先に一度流し、覚えた状態で頭から始める。先に流した分の出力は使わない。
        if let warmUp = warmUp(reference: reference, lead: lead, count: mic.count, hop: hop) {
            for start in stride(from: warmUp.lowerBound, to: warmUp.upperBound, by: hop) { try process(at: start) }
            // 先に流した音の続きが頭に混ざらないよう、間に無音を挟む。
            for _ in 0..<Tuning.echoWarmUpFlushHops { try process(at: nil) }
        }
        for start in stride(from: 0, to: mic.count, by: hop) {
            try process(at: start)
            output.append(contentsOf: outHop.prefix(min(hop, mic.count - start)))
        }
        return (output, windows(mic: mic, reference: reference, output: output, lead: lead))
    }

    /// 先に流す範囲（マイクの時刻の標本）。相手の声が聞こえ始めてから `Tuning.echoWarmUpSeconds` 秒。相手が話さなければ nil。
    static func warmUp(reference: [Float], lead: Int, count: Int, hop: Int) -> Range<Int>? {
        var buffer = [Float](repeating: 0, count: hop)
        let threshold = powf(10, EchoRemoval.speakingLevel / 10) * Float(hop)
        for start in stride(from: 0, to: count, by: hop) {
            fill(&buffer, from: reference, start: start + lead)
            guard vDSP.sumOfSquares(buffer) >= threshold else { continue }
            return start..<min(count, start + Int(Tuning.echoWarmUpSeconds * Double(ModelAudio.sampleRate)))
        }
        return nil
    }

    /// 失敗したら 0。
    private static func makeContext(modelPath: String, threads: Int) -> localvqe_ctx_t {
        let options = localvqe_options_new()
        guard options != 0 else { return 0 }
        // 設定は作成後の処理に使われない。どの戻り方でも解放する。
        defer { localvqe_options_free(options) }
        guard localvqe_options_set_model_path(options, modelPath) == 0,
            localvqe_options_set_threads(options, Int32(clamping: threads)) == 0
        else { return 0 }
        return localvqe_new_with_options(options)
    }

    /// 足りない所は 0 で埋める。
    static func fill(_ buffer: inout [Float], from signal: [Float], start: Int) {
        for index in buffer.indices {
            let source = start + index
            buffer[index] = signal.indices.contains(source) ? signal[source] : 0
        }
    }

    /// 1 秒ごとの効き目。
    static func windows(mic: [Float], reference: [Float], output: [Float], lead: Int = 0) -> [EchoReduction] {
        let size = ModelAudio.sampleRate
        var result: [EchoReduction] = []
        var start = 0
        while start < output.count {
            if Task.isCancelled { return [] }
            let end = min(start + size, output.count)
            func rms(_ samples: [Float], offset: Int = 0) -> Double {
                let lower = max(0, min(start + offset, samples.count))
                let upper = max(0, min(end + offset, samples.count))
                var sum = 0.0
                for index in lower..<upper { sum += Double(samples[index]) * Double(samples[index]) }
                return (sum / Double(max(end - start, 1))).squareRoot()
            }
            let reference = rms(reference, offset: lead)
            result.append(
                EchoReduction(
                    remoteLevel: Float(reference > 0 ? 20 * log10(reference) : -120),
                    decibels: Float(20 * log10(max(rms(mic), 1e-12) / max(rms(output), 1e-12)))))
            start = end
        }
        return result
    }
}
