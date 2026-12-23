import Foundation
import MinutesCore

package struct LocalAudio: AudioLoading {
    package init() {}
    package func read(_ url: URL) throws(AudioReadError) -> DecodedAudio {
        try AudioFileReader.decode(url)
    }
    package func prefix(_ url: URL, maxSeconds: Double) throws(AudioReadError) -> (samples: [Float], sampleRate: Int) {
        try AudioFileReader.readPrefix(url, maxSeconds: maxSeconds)
    }
}

package struct LocalEchoCanceller: EchoCancelling {
    private let modelPath: String
    /// スレッド数。0 は LocalVQE の自動。
    package let threads: Int
    package init(modelPath: String, threads: Int = Tuning.echoThreads) {
        self.modelPath = modelPath
        self.threads = threads
    }

    package func cancel(mic: [Float], reference: [Float], referenceLead: Double) throws
        -> (samples: [Float], windows: [EchoReduction])
    {
        guard FileManager.default.fileExists(atPath: modelPath) else { throw EchoFailure.missingModel }
        return try EchoCanceller.cancel(
            mic: mic, reference: reference, referenceLead: referenceLead, modelPath: modelPath,
            threads: threads)
    }
}
