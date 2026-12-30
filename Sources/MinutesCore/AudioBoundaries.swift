import Foundation

/// モデル用の音声と、エコー判定に必要な元の第1チャンネルが同一かどうか。
package struct DecodedAudio: Sendable {
    package let samples: [Float]
    package let matchesEchoInput: Bool

    package init(samples: [Float], matchesEchoInput: Bool) {
        self.samples = samples
        self.matchesEchoInput = matchesEchoInput
    }
}

package protocol AudioLoading: Sendable {
    func read(_ url: URL) throws -> DecodedAudio
    func prefix(_ url: URL, maxSeconds: Double) throws -> (samples: [Float], sampleRate: Int)
}

package protocol EchoCancelling: Sendable {
    func cancel(mic: [Float], reference: [Float], referenceLead: Double) throws
        -> (samples: [Float], windows: [EchoReduction])
}

package enum EchoFailure: Error {
    case missingModel
}

/// エコー除去の前後を比べた 1 秒分の記録。
package struct EchoReduction: Sendable, Equatable {
    /// 相手側の音量（dBFS）。
    package let remoteLevel: Float
    /// マイクの音量が下がった量（dB）。
    package let decibels: Float

    package init(remoteLevel: Float, decibels: Float) {
        self.remoteLevel = remoteLevel
        self.decibels = decibels
    }
}

/// 除去した音声を使ってよいかの判定。相手が話している間だけ音量が下がっていれば、相手の声が消えたとみなす。
package enum EchoRemoval: String, Sendable {
    case removed
    /// 相手が話している間も、ほとんど下がらなかった。
    case tooWeak
    /// 相手が黙っている間に、音量が上がった。元の声を壊したおそれがある。
    case harmedQuiet
    /// 相手が話す時間か黙る時間が足りず、比べられない。
    case unconfirmed

    /// 相手が話しているとみなす音量（dBFS）。
    package static let speakingLevel: Float = -45
    /// 除去できたとみなす下がり方（dB）。話している間の値と、黙っている間との差の両方に使う。
    private static let requiredDrop: Float = 3
    /// 黙っている間に許す音量の増え方（dB）。
    private static let allowedRise: Float = 1
    /// それぞれに要る秒数。
    private static let requiredSeconds = 10

    package init(_ seconds: [EchoReduction]) {
        let speaking = seconds.filter { $0.remoteLevel >= Self.speakingLevel }.map(\.decibels).sorted()
        let quiet = seconds.filter { $0.remoteLevel < Self.speakingLevel }.map(\.decibels).sorted()
        guard min(speaking.count, quiet.count) >= Self.requiredSeconds else {
            self = .unconfirmed
            return
        }
        let drop = speaking[speaking.count / 2]
        let quietDrop = quiet[quiet.count / 2]
        if quietDrop < -Self.allowedRise {
            self = .harmedQuiet
        } else {
            self = min(drop, drop - quietDrop) >= Self.requiredDrop ? .removed : .tooWeak
        }
    }

    /// 元のマイクの音声を使うときの警告。
    package var warning: String? {
        switch self {
        case .removed: nil
        case .tooWeak: "エコー除去の効果がほとんど無かったため、マイクは元の音声を使いました。"
        case .harmedQuiet: "エコー除去で相手の声以外の音が変わったため、マイクは元の音声を使いました。"
        case .unconfirmed: "エコー除去の効果を確かめられなかったため、マイクは元の音声を使いました。"
        }
    }
}
