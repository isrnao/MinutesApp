import Foundation

/// 録音を聞き返すときに選べる音源。
package enum RecordingTrack: String, Sendable, CaseIterable {
    case mix, app, mic
}

/// 会議の時刻（文字起こしと同じく、アプリ音声の頭からの秒）と、音源ごとのファイルの中の秒の対応。
package struct PlaybackTimeline: Sendable, Equatable {
    /// ファイルの中の秒 − 会議の時刻。確かめられない音源は入れない。
    private let offsets: [RecordingTrack: Double]

    /// - Parameters:
    ///   - micDelay: 保存されたずれ（マイク − アプリ音声、秒）。説明のファイルを読めなければ nil。
    ///   - appFrames: アプリ音声の長さ（標本の数）。ずれが負のときだけ要る。ファイルが無ければ nil。
    ///   - micFrames: マイクの長さ。
    package init(
        micDelay: Double?, appFrames: Int?, micFrames: Int?, sampleRate: Int = ModelAudio.sampleRate
    ) {
        // アプリ音声は時刻の基準そのものなので、ずれが分からなくても決まる。
        var offsets: [RecordingTrack: Double] = [.app: 0]
        if let micDelay, micDelay.isFinite {
            let delay = MicDelay.clamped(micDelay)
            offsets[.mic] = -delay
            if delay >= 0 {
                offsets[.mix] = 0
            } else if let appFrames, appFrames > 0 {
                // ミックスを作ったときと同じ決まりで、アプリ音声の先頭に足した無音を求める。
                // 録音の仕上げで無音を足した会議は、保存されたずれが 0 なので、ここには来ない。
                let layout = AudioMixing.Layout(
                    appFrames: appFrames, micFrames: micFrames ?? 0, sampleRate: sampleRate, micDelay: micDelay)
                offsets[.mix] = Double(layout.appPadding) / Double(sampleRate)
            }
        }
        self.offsets = offsets
    }

    /// 対応を確定できなければ nil。結果はファイルの長さの外になりうる。
    package func fileTime(atMeetingTime seconds: Double, in track: RecordingTrack) -> Double? {
        offsets[track].map { seconds + $0 }
    }

    package func meetingTime(atFileTime seconds: Double, in track: RecordingTrack) -> Double? {
        offsets[track].map { seconds - $0 }
    }
}
