import Accelerate

/// スピーカーから出た相手の声が、マイクに回り込んでいるかを調べる。
///
/// 両方の音量を 10ms ごとに並べ、10 秒の区切りごとに、マイク側を前後 0.2 秒までずらして最も似る所を探す。
/// 似た区切りが十分にあれば「回り込みあり」。基準の値は、実際の録音 86 組で決められたもの
/// （回り込みのある会議は 34%・60%・77%、無い 20 本は 0%）。
package struct MicrophoneLeak: Sendable, Equatable {
    /// 調べる長さ（相手の音が届いてからの 10 分）。
    package static let analysisSeconds = 600.0

    private static let framesPerSecond = 100
    private static let windowFrames = 10 * framesPerSecond
    private static let searchFrames = framesPerSecond / 5
    /// これ以下の音量（平均の二乗。-70dBFS）は無音とみなす。
    private static let silentPower = 1e-7
    private static let similarityThreshold = 0.7

    /// 比べられた区切りごとの、最も高い相関。
    let similarities: [Double]

    package var windowsScored: Int { similarities.count }
    package var windowsAffected: Int { similarities.count { $0 > Self.similarityThreshold } }
    package var affectedShare: Double { Double(windowsAffected) / Double(max(windowsScored, 1)) }
    package var isAffected: Bool { windowsScored >= 3 && windowsAffected >= 2 && affectedShare > 0.15 }

    /// どちらかがほぼ無音か、10 秒に満たないなら nil。
    /// - Parameters:
    ///   - micDelay: マイク − 相手側（秒）。正ならマイクが遅れて始まった。
    ///   - maxSamples: 調べる長さの上限（配列は写さない）。
    package init?(remote: [Float], mic: [Float], sampleRate: Int, micDelay: Double = 0, maxSamples: Int = .max) {
        let frameLength = sampleRate / Self.framesPerSecond
        guard frameLength > 0 else { return nil }
        // 区切りの長さに近いずれは、区切りの中でずらしても重ならない。秒の単位は先に頭をそろえ、残りだけをずらす。
        let delay = MicDelay.orZero(micDelay)
        let wholeSeconds = Int(delay)
        var remoteStart = max(0, wholeSeconds) * sampleRate
        var micStart = max(0, -wholeSeconds) * sampleRate
        // 相手を待っている間は、相手側に何も無い。区切りごと飛ばし、話し始めてからを調べる。
        let window = Self.windowFrames * frameLength
        while remoteStart + window <= remote.count, remote[remoteStart..<(remoteStart + window)].allSatisfy({ $0 == 0 })
        {
            remoteStart += window
            micStart += window
        }
        let frames = min(remote.count - remoteStart, mic.count - micStart, maxSamples) / frameLength
        guard frames >= Self.windowFrames,
            let remoteLevels = Self.levels(remote, from: remoteStart, frames: frames, frameLength: frameLength),
            let micLevels = Self.levels(mic, from: micStart, frames: frames, frameLength: frameLength)
        else { return nil }
        // マイクが遅れて始まった分だけ、同じ声はマイクのファイルの前の方にある。
        let expected = -Int(((delay - Double(wholeSeconds)) * Double(Self.framesPerSecond)).rounded())
        let shifts = (expected - Self.searchFrames)...(expected + Self.searchFrames)
        similarities = stride(from: 0, through: frames - Self.windowFrames, by: Self.windowFrames).compactMap { start in
            let range = start..<(start + Self.windowFrames)
            let remote = Window(remoteLevels[range])
            let mic = Window(micLevels[range])
            return shifts.compactMap { remote.similarity(to: mic, shiftedBy: $0) }.max()
        }
        if similarities.isEmpty { return nil }
    }

    /// 10ms ごとの音量（RMS）。全体がほぼ無音なら nil。
    private static func levels(_ samples: [Float], from first: Int, frames: Int, frameLength: Int) -> [Double]? {
        let powers = (0..<frames).map { frame in
            let start = first + frame * frameLength
            return samples[start..<(start + frameLength)].reduce(0.0) { $0 + Double($1) * Double($1) }
                / Double(frameLength)
        }
        guard vDSP.mean(powers) > silentPower else { return nil }
        return powers.map { $0.squareRoot() }
    }

    /// 10 秒分の音量。ずらすたびに平均と散らばりを数え直さないよう、累計を持つ。
    private struct Window {
        let levels: [Double]
        private var sums: [Double] = [0]
        private var squares: [Double] = [0]

        init(_ slice: ArraySlice<Double>) {
            levels = Array(slice)
            for level in levels {
                sums.append(sums[sums.count - 1] + level)
                squares.append(squares[squares.count - 1] + level * level)
            }
        }

        /// 相手を `shift` だけずらしたときに重なる部分の相関。片方の音量が変わらなければ nil。
        func similarity(to other: Window, shiftedBy shift: Int) -> Double? {
            let length = levels.count - abs(shift)
            guard length > 1 else { return nil }
            let mine = max(0, -shift)..<(max(0, -shift) + length)
            let theirs = max(0, shift)..<(max(0, shift) + length)
            guard let spread = spread(mine), let otherSpread = other.spread(theirs) else { return nil }
            let product = vDSP.dot(levels[mine], other.levels[theirs])
            let shared = product - sum(mine) * other.sum(theirs) / Double(length)
            return shared / (spread * otherSpread).squareRoot()
        }

        private func sum(_ range: Range<Int>) -> Double { sums[range.upperBound] - sums[range.lowerBound] }

        /// 平均からの散らばり（二乗の和）。累計の引き算で残る誤差は、変化なしとして扱う。
        private func spread(_ range: Range<Int>) -> Double? {
            let total = squares[range.upperBound] - squares[range.lowerBound]
            let mean = sum(range)
            let spread = total - mean * mean / Double(range.count)
            return spread > squares[squares.count - 1] * 1e-12 ? spread : nil
        }
    }
}
