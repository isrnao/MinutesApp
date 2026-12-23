import AVFoundation
import Testing

@testable import MinutesAudio

@Suite struct AudioFormatsTests {
    @Test func modelFormatIs16kMonoFloat() {
        let format = AudioFormats.model()
        #expect(format.sampleRate == 16_000)
        #expect(format.channelCount == 1)
        #expect(format.commonFormat == .pcmFormatFloat32)
    }
}
