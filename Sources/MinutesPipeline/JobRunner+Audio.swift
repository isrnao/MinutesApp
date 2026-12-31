import Foundation
import MinutesCore

extension JobRunner {
    struct LoadedAudio {
        var tracks: [TrackAudio]
        var viability: UsableTracks
        var micDelay: Double
        /// 変換が必要だった音声だけ、判定用に元のチャンネルを読み直す。
        var originalInputs: (app: URL, mic: URL)?
        var duration: Double { tracks.map(\.duration).max() ?? 0 }
    }

    func loadAudio(_ audio: JobSpec.Audio, includeMicrophone: Bool, allowMissingTrack: Bool = false) throws
        -> LoadedAudio
    {
        // 自前の録音で、ファイル自体が存在しない場合だけ片側を空として扱う。
        // 権限エラーやデコード失敗、CLI で明示されたファイルの欠損は隠さない。
        func readTrack(_ url: URL) throws -> DecodedAudio {
            do { return try deps.audio.read(url) } catch {
                guard allowMissingTrack else { throw error }
                let readError = error
                do {
                    _ = try FileManager.default.attributesOfItem(atPath: url.path)
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
                {
                    return DecodedAudio(samples: [], matchesEchoInput: true)
                }
                throw readError
            }
        }
        switch audio {
        case .single(let url):
            let samples = try deps.audio.read(url).samples
            let viable = samples.count >= Tuning.minimumTranscribableFrames
            return LoadedAudio(
                tracks: viable ? [TrackAudio(track: .single, samples: samples)] : [],
                viability: viable ? .bothSides : .unusable, micDelay: 0, originalInputs: nil)
        case .dual(let appURL, let micURL, let rawDelay):
            let delay = MicDelay.clamped(rawDelay)
            let app = try readTrack(appURL)
            guard includeMicrophone else {
                let viable = app.samples.count >= Tuning.minimumTranscribableFrames
                return LoadedAudio(
                    tracks: viable ? [TrackAudio(track: .remote, samples: app.samples)] : [],
                    viability: viable ? .microphoneExcluded : .unusable, micDelay: delay, originalInputs: nil)
            }
            let mic = try readTrack(micURL)
            let viability = UsableTracks(appFrames: app.samples.count, micFrames: mic.samples.count)
            var tracks: [TrackAudio] = []
            if viability.carriesApp { tracks.append(TrackAudio(track: .remote, samples: app.samples)) }
            if viability.carriesMic { tracks.append(TrackAudio(track: .local, samples: mic.samples)) }
            return LoadedAudio(
                tracks: tracks, viability: viability, micDelay: delay,
                originalInputs: app.matchesEchoInput && mic.matchesEchoInput ? nil : (appURL, micURL))
        }
    }

    /// エコーの判定（先頭 10 分、最初のチャンネル、ファイルの周波数のまま）。
    func measureEcho(_ loaded: LoadedAudio) -> EchoReport {
        guard loaded.tracks.count == 2 else { return .notMeasured }
        let leak: MicrophoneLeak?
        if let inputs = loaded.originalInputs {
            guard let app = try? deps.audio.prefix(inputs.app, maxSeconds: MicrophoneLeak.analysisSeconds),
                let mic = try? deps.audio.prefix(inputs.mic, maxSeconds: MicrophoneLeak.analysisSeconds),
                app.sampleRate == mic.sampleRate
            else { return .notMeasured }
            leak = MicrophoneLeak(
                remote: app.samples, mic: mic.samples, sampleRate: app.sampleRate, micDelay: loaded.micDelay)
        } else {
            leak = MicrophoneLeak(
                remote: loaded.tracks[0].samples, mic: loaded.tracks[1].samples,
                sampleRate: ModelAudio.sampleRate, micDelay: loaded.micDelay,
                maxSamples: Int(MicrophoneLeak.analysisSeconds * Double(ModelAudio.sampleRate)))
        }
        return leak.map(EchoReport.init) ?? .notMeasured
    }
}
