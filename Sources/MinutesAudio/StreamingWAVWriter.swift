import Foundation
import MinutesCore

/// 16kHz・モノラル・16bit の WAV を、書きながら見出しを定期的に直す。
/// アプリが落ちても、最後に見出しを直した所までは普通の WAV として読める。残りは次の起動で `WAVRepair` が直す。
///
/// 録音のコールバックの外（書き込み用の直列のキュー）から呼ぶ。
///
/// `@unchecked Sendable`: ロックは持たない。使うのは一度に 1 つのキューだけ（録音中は CaptureOutput の書き込みキュー、
/// 止めたあとは `RecordingSession`）。取り込みの部品の `finishWriting()` は書き込みキューの書き残しを待ってから戻るので、重ならない。
package final class StreamingWAVWriter: @unchecked Sendable {
    package static let headerSize = 44
    package typealias WriteData = (FileHandle, Data) throws -> Void

    private let handle: FileHandle
    private let writeData: WriteData
    private let sampleRate: Int
    /// 書き終えた音の長さ。書くときは、いつもこの続きから書く。途中で失敗した分は、次に書く音で上書きされる。
    private var dataBytes = 0
    private var bytesSinceHeader = 0
    /// これだけ書いたら見出しを直す（5 秒分）。
    private let headerInterval: Int
    private var scratch: [Int16] = []

    package let url: URL

    /// - Parameter writeData: 音を書く操作。書き込みの失敗を試すテストで差し替える。
    package init(
        url: URL, sampleRate: Int = ModelAudio.sampleRate, checkpoint: Bool = true,
        writeData: @escaping WriteData = { try $0.write(contentsOf: $1) }
    ) throws {
        self.url = url
        self.writeData = writeData
        self.sampleRate = sampleRate
        // 作成後に置き換える一時ファイルは、閉じるときだけ同期する。
        self.headerInterval = checkpoint ? sampleRate * 2 * 5 : .max
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteNoPermission) }
        handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Self.header(dataBytes: 0, sampleRate: sampleRate))
    }

    /// Float（−1〜1）を 16bit にして書く。
    package func append(_ samples: UnsafeBufferPointer<Float>) throws {
        guard !samples.isEmpty else { return }
        scratch.removeAll(keepingCapacity: true)
        scratch.reserveCapacity(samples.count)
        for value in samples {
            scratch.append(Int16((max(-1, min(1, value)) * 32_767).rounded()))
        }
        try handle.seek(toOffset: end)
        try scratch.withUnsafeBytes { try writeData(handle, Data($0)) }
        advance(by: samples.count * 2)
    }

    /// 無音を足す（作り直しやスリープの空白）。ファイルを伸ばすだけで、伸びた所は 0 として読める。
    /// 何時間分でもすぐに終わり、APFS では容量も使わない。
    package func appendSilence(frames: Int) throws {
        guard frames > 0 else { return }
        let bytes = frames * 2
        // 書きかけで失敗した音が残っていると、無音の所に混ざるので、先に除く。
        try handle.truncate(atOffset: end)
        try handle.truncate(atOffset: end + UInt64(bytes))
        advance(by: bytes)
    }

    private var end: UInt64 { UInt64(Self.headerSize + dataBytes) }

    private func advance(by bytes: Int) {
        dataBytes += bytes
        bytesSinceHeader += bytes
        guard bytesSinceHeader >= headerInterval else { return }
        // 見出しを直せなくても、音は書けている。次に音を書いたときに、もう一度直す。
        try? rewriteHeader()
    }

    package var frameCount: Int { dataBytes / 2 }

    /// 書きかけで失敗した音が残っていれば除き、見出しを直して閉じる。
    package func close() throws {
        defer { try? handle.close() }
        try handle.truncate(atOffset: end)
        try rewriteHeader()
    }

    private func rewriteHeader() throws {
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Self.header(dataBytes: dataBytes, sampleRate: sampleRate))
        try handle.synchronize()
        bytesSinceHeader = 0
    }

    package static func header(dataBytes: Int, sampleRate: Int) -> Data {
        var data = Data()
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(UInt32(clamping: 36 + dataBytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append32(16)
        append16(1)  // PCM
        append16(1)  // モノラル
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))
        append16(2)
        append16(16)
        data.append(contentsOf: Array("data".utf8))
        append32(UInt32(clamping: dataBytes))
        return data
    }
}

/// 落ちたときに見出しが古いままの WAV を、ファイルの大きさに合わせて直す。
package enum WAVRepair {
    /// このアプリが書いた形（44 バイトの見出し）の WAV だけを直す。直したら true。
    @discardableResult
    package static func repair(_ url: URL, sampleRate: Int = ModelAudio.sampleRate) throws -> Bool {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        guard size >= StreamingWAVWriter.headerSize else { return false }
        try handle.seek(toOffset: 0)
        guard let header = try handle.read(upToCount: StreamingWAVWriter.headerSize),
            header.prefix(4) == Data("RIFF".utf8), header[36..<40] == Data("data".utf8)
        else { return false }
        let dataBytes = (size - StreamingWAVWriter.headerSize) / 2 * 2
        let recorded = header[40..<44].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        guard Int(recorded) != dataBytes else { return false }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: StreamingWAVWriter.header(dataBytes: dataBytes, sampleRate: sampleRate))
        return true
    }
}
