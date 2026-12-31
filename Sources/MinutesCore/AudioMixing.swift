import Foundation

/// 2 本の録音から 1 本のミックス（`_ミックス.wav`）を作る。
/// ミックスは音声 1 本として取り込むときに使う。2 本の経路の文字起こしには使わない。
package enum AudioMixing {
    /// - Parameter micDelay: マイク − 相手側（秒）。±30 秒で切り詰める。
    package static func mix(app: [Float], mic: [Float], sampleRate: Int, micDelay: Double) -> [Float] {
        let layout = Layout(appFrames: app.count, micFrames: mic.count, sampleRate: sampleRate, micDelay: micDelay)
        var micSamples = mic
        if !app.isEmpty, !mic.isEmpty, sampleRate >= 50 {
            var gate = EchoGate(layout)
            gate.analyze(app, from: 0)
            gate.suppress(&micSamples, from: 0)
        }
        let a = layout.appPadding == 0 ? app : [Float](repeating: 0, count: layout.appPadding) + app
        let b = layout.micPadding == 0 ? micSamples : [Float](repeating: 0, count: layout.micPadding) + micSamples
        return mixTracks(a, b)
    }

    /// 波形の先頭に足す無音と、エコーの照合位置は別々に決める。
    package struct Layout {
        package let appPadding: Int
        package let micPadding: Int
        fileprivate let appFrames: Int
        fileprivate let micFrames: Int
        fileprivate let window: Int
        fileprivate let offset: Int

        package init(appFrames: Int, micFrames: Int, sampleRate: Int, micDelay: Double) {
            self.appFrames = appFrames
            self.micFrames = micFrames
            window = max(1, sampleRate / 50)
            let delay = Int(MicDelay.clamped(micDelay) * Double(sampleRate))
            offset = delay / window
            appPadding = delay < 0 && -delay < appFrames ? -delay : 0
            micPadding = delay > 0 && delay < micFrames ? delay : 0
        }
    }

    /// 重なる所は平均、長い方のはみ出しはそのまま。
    package static func mixTracks(_ a: [Float], _ b: [Float]) -> [Float] {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        let shared = min(a.count, b.count)
        var result = [Float](repeating: 0, count: max(a.count, b.count))
        for index in 0..<shared { result[index] = (a[index] + b[index]) / 2 }
        if a.count > shared {
            for index in shared..<a.count { result[index] = a[index] }
        } else if b.count > shared {
            for index in shared..<b.count { result[index] = b[index] }
        }
        return result
    }

    /// 簡易のエコー抑制。20ms の窓で相手側の RMS が 0.01 を超えたら、その窓の前 40ms・後ろ 200ms の間の
    /// マイクを 0 にする（相手の声がマイクに入った分を消す。同時に話すと自分の声も消える）。
    package struct EchoGate {
        private let layout: Layout
        private var muted: [Bool]

        package init(_ layout: Layout) {
            self.layout = layout
            muted = [Bool](repeating: false, count: layout.appFrames / layout.window)
        }

        /// 相手側の元の時刻で、20ms の境界に合わせて渡す。最後の端数は使わない。
        package mutating func analyze(_ samples: [Float], from start: Int) {
            let window = layout.window
            precondition(start % window == 0)
            for index in 0..<(samples.count / window) {
                let first = index * window
                var sum: Float = 0
                for i in first..<(first + window) { sum += samples[i] * samples[i] }
                guard (sum / Float(window)).squareRoot() > 0.01 else { continue }
                let center = start / window + index
                for i in max(0, center - 2)...min(muted.count - 1, center + 10) { muted[i] = true }
            }
        }

        /// マイクの元の時刻で判定。無音の挿入でブロック境界が窓の途中になる場合もある。
        package func suppress(_ samples: inout [Float], from start: Int) {
            let window = layout.window
            let end = min(start + samples.count, layout.micFrames / window * window)
            var position = start
            while position < end {
                let index = position / window
                let next = min(end, (index + 1) * window)
                let appIndex = index + layout.offset
                if muted.indices.contains(appIndex), muted[appIndex] {
                    for i in (position - start)..<(next - start) { samples[i] = 0 }
                }
                position = next
            }
        }
    }
}

/// 録音の作り直しやスリープでできた空白を、0 で埋める量を決める。
/// 最初のバッファーの時刻からの期待の長さと、書いた長さの差を埋める。600 秒を超える空白は壊れた時刻とみなして埋めない。
package struct TimelineGapFiller: Sendable {
    package static let maxFillSeconds = 600.0
    /// 期待より短いずれ（バッファーの揺れ）は埋めない（50ms）。
    package static let toleranceSeconds = 0.05

    private let sampleRate: Int
    private var anchorSeconds: Double?
    private var accountedFrames = 0

    package init(sampleRate: Int) {
        self.sampleRate = sampleRate
    }

    /// 変換に失敗した最初のバッファーなど、まだ書いていない時刻を起点にする。
    package mutating func noteStartIfNeeded(_ time: Double) {
        if anchorSeconds == nil { anchorSeconds = time }
    }

    /// バッファーを書く前に呼ぶ。`time` はそのバッファーの頭の時刻（スリープ中も進む時計の秒）。
    /// 返した数だけ 0 を先に書く。
    package mutating func framesToPad(beforeBufferAt time: Double, frames: Int) -> Int {
        guard let anchor = anchorSeconds else {
            anchorSeconds = time
            accountedFrames += frames
            return 0
        }
        let expected = Int(((time - anchor) * Double(sampleRate)).rounded())
        let gap = expected - accountedFrames
        accountedFrames += frames
        guard Double(gap) > Self.toleranceSeconds * Double(sampleRate) else { return 0 }
        // 長すぎて書かない空白も時刻の計算には反映し、次の空白を独立して扱う。
        accountedFrames += gap
        return Double(gap) <= Self.maxFillSeconds * Double(sampleRate) ? gap : 0
    }

    /// 最初のバッファーの時刻（2 本のずれの計算に使う）。
    package var startTime: Double? { anchorSeconds }
}
