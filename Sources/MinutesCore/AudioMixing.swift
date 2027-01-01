import Foundation

/// 2 本の録音から 1 本のミックス（`_ミックス.wav`）を作る。
/// ミックスは音声 1 本として取り込むときに使う。2 本の経路の文字起こしには使わない。
package enum AudioMixing {
    /// - Parameter micDelay: マイク − 相手側（秒）。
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
            let delay = Int(MicDelay.orZero(micDelay) * Double(sampleRate))
            offset = delay / window
            // 音の無い側には足さない。
            appPadding = appFrames > 0 ? max(0, -delay) : 0
            micPadding = micFrames > 0 ? max(0, delay) : 0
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

/// 届いた音を、録音の時間軸（`RecordingClock`）に並べる。音ごとに、録音の頭から何標本目に置くかを決める。
package struct TrackTimeline: Sendable {
    /// 直前の音の終わりとのずれがこれより短ければ、バッファーの揺れとみて続けて置く（50ms）。
    private static let toleranceSeconds = 0.05

    private let sampleRate: Int
    private var hasStarted = false
    /// 置いた音の終わり（標本）。
    package private(set) var end = 0

    package init(sampleRate: Int) {
        self.sampleRate = sampleRate
    }

    /// 次の音を置く位置（標本）。`time` はその音の時刻（録音を始めてからの秒）。前の音には重ねない。
    package mutating func place(_ frames: Int, at time: Double) -> Int {
        let expected = Int((time * Double(sampleRate)).rounded())
        // 最初の音の位置が 2 本の音のそろい方を決めるので、短いずれも残す。
        let tolerance = hasStarted ? Int(Self.toleranceSeconds * Double(sampleRate)) : 0
        hasStarted = true
        let position = expected - end > tolerance ? expected : end
        end = position + frames
        return position
    }
}
