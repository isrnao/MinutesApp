import Foundation
import MinutesAudio
import MinutesCore
import MinutesPipeline
import os

package struct FinishedRecording: Sendable, Equatable {
    package var id: UUID
    package var files: RecordingFiles
    package var metadata: RecordingMetadata
    package var warnings: [String]

    /// キュー保存と目印解除の間で落ちても、同じ ID のジョブを再利用する。
    package func enqueue(in queue: JobQueue, settings: JobSettings? = nil) async -> Bool {
        var spec = JobSpec(
            id: id, title: metadata.title, meetingStart: metadata.startedAt,
            enqueuedAt: metadata.stoppedAt,
            audio: .dual(app: files.app, mic: files.mic, micDelay: metadata.micDelaySeconds), recordings: files)
        spec.settings = settings
        spec.recordingWarnings = warnings.isEmpty ? nil : warnings
        guard await queue.enqueue(spec) else { return false }
        try? FileManager.default.removeItem(at: files.marker)
        return true
    }
}

/// 相手側とマイクの 2 本を録る。
///
/// - マイクを先に開き、タップは後（Bluetooth の HFP への切り替えを、集約デバイスより前に済ませる）。
/// - マイクが開けなければ、マイク無しで続ける。タップが開けなければ失敗（相手の声が録れない）。
/// - 止めたら、2 本の時刻のずれを測り、マイクが先に始まっていれば相手側の先頭に 0 を足して 0 にそろえ、
///   ミックスと補助ファイルを書く。目印はキューへの保存後に消す。
@available(macOS 14.2, *)
package final class RecordingSession: Sendable {
    private let id: UUID
    private let markerLease: FileLease
    package let files: RecordingFiles
    private let title: String
    private let appName: String
    private let startedAt: Date
    private let tap: ProcessTapCapture
    private let mic: MicCapture?
    private let appWriter: StreamingWAVWriter
    private let micWriter: StreamingWAVWriter
    private let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "recording")
    package let startWarnings: [String]

    /// 録音を始める。
    package init(
        id: UUID, directory: URL, name: String, title: String, appName: String, target: ProcessSelection.Target,
        startedAt: Date,
        openLease: (URL) throws -> FileLease? = { try FileLease(at: $0, create: false) }
    ) throws(CaptureError) {
        let files = RecordingFiles(directory: directory, name: name)
        self.id = id
        self.files = files
        self.title = title
        self.appName = appName
        self.startedAt = startedAt
        var createdMarker = false
        var createdApp = false
        var createdMic = false
        func abandonCreatedFiles() {
            if createdMic { try? FileManager.default.removeItem(at: files.mic) }
            if createdApp { try? FileManager.default.removeItem(at: files.app) }
            if createdMarker { try? FileManager.default.removeItem(at: files.marker) }
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw .folderUnavailable
        }
        do {
            try SecureFile.write(Data(id.uuidString.utf8), to: files.marker)
            createdMarker = true
        } catch {
            throw .markerUnwritable
        }
        do {
            guard let lease = try openLease(files.marker) else { throw CaptureError.lockUnavailable }
            markerLease = lease
        } catch let error as CaptureError {
            abandonCreatedFiles()
            throw error
        } catch {
            abandonCreatedFiles()
            throw .lockUnavailable
        }
        do {
            appWriter = try StreamingWAVWriter(url: files.app)
            createdApp = true
        } catch {
            // 見出しまで書けずに落ちても、作りかけの WAV を残さない。
            createdApp = FileManager.default.fileExists(atPath: files.app.path)
            abandonCreatedFiles()
            throw .wavUnwritable
        }
        do {
            micWriter = try StreamingWAVWriter(url: files.mic)
            createdMic = true
        } catch {
            createdMic = FileManager.default.fileExists(atPath: files.mic.path)
            abandonCreatedFiles()
            throw .wavUnwritable
        }
        var warnings: [String] = []
        let mic = MicCapture(writer: micWriter)
        do throws(CaptureError) {
            try mic.start()
            self.mic = mic
        } catch {
            warnings.append("Microphone could not be opened — recording the meeting app only")
            self.mic = nil
        }
        tap = ProcessTapCapture(pids: target.pids, writer: appWriter)
        do throws(CaptureError) {
            try tap.start()
        } catch {
            self.mic?.stop()
            _ = self.mic?.finishWriting()
            try? appWriter.close()
            try? micWriter.close()
            // 相手の音を録れなかった録音は始まっていない。次の起動で拾い直さないよう片付ける。
            files.removeAll()
            throw error
        }
        startWarnings = warnings
    }

    /// スリープからの復帰などで、両方を作り直す。空白は 0 で埋まる。
    package func restartCaptures() {
        tap.rebuild()
        mic?.rebuild()
    }

    /// 相手の音が一度でも届いたか。
    package var hasMeetingAudio: Bool { tap.hasSound }

    /// 相手側の作り直しを打ち切ったままか。
    package var meetingAudioCaptureLost: Bool { tap.rebuildGaveUp }

    /// マイクの作り直しを打ち切ったままか。マイクを開けなかった録音では false。
    package var microphoneCaptureLost: Bool { mic?.rebuildGaveUp ?? false }

    /// 止めて、録った音を残さない（自動で始まった録音を、利用者がすぐに断ったとき）。
    package func discard() {
        mic?.stop()
        tap.stop()
        _ = mic?.finishWriting()
        _ = tap.finishWriting()
        for writer in [appWriter, micWriter] { try? writer.close() }
        files.removeAll()
    }

    /// 止めて、ファイルを仕上げる。
    package func stop(at stoppedAt: Date) -> FinishedRecording {
        var warnings = startWarnings
        mic?.stop()
        tap.stop()
        if mic?.finishWriting() == false { warnings.append("Microphone recording lost audio during writing") }
        if !tap.finishWriting() { warnings.append("Meeting app recording lost audio during writing") }
        let appStart = tap.firstBufferTime
        let micStart = mic?.firstBufferTime
        for writer in [appWriter, micWriter] {
            do { try writer.close() } catch {
                warnings.append("Recording file could not be finalized")
            }
        }
        // 片方だけ長く無音なら、処理の記録に残す。
        if tap.longestSilenceSeconds >= 60 { warnings.append("The meeting app audio was silent for over 60 seconds") }
        if let mic, mic.longestSilenceSeconds >= 60 { warnings.append("The microphone was silent for over 60 seconds") }
        if tap.rebuildInterrupted { warnings.append(RecordingWarning.meetingAudioRebuildFailed) }
        if mic?.rebuildInterrupted == true { warnings.append(RecordingWarning.microphoneRebuildFailed) }

        // ずれ = マイク − 相手側。両方の最初のバッファーが取れたときだけ測る。
        var micDelay = 0.0
        if let appStart, let micStart { micDelay = MicDelay.clamped(micStart - appStart) }
        if micDelay < 0 {
            micDelay = (try? Self.prependSilence(to: files.app, seconds: -micDelay)) == true ? 0 : micDelay
        }
        let metadata = RecordingMetadata(
            title: title, appName: appName, startedAt: startedAt, stoppedAt: stoppedAt, micDelaySeconds: micDelay,
            files: files)
        do {
            try metadata.write(to: files.meta)
            try RecordingRecovery.writeMix(files: files, micDelay: micDelay)
        } catch {
            warnings.append("Mix or metadata could not be written")
            logger.error("recording_finish_failed")
        }
        return FinishedRecording(id: id, files: files, metadata: metadata, warnings: warnings)
    }

    /// 相手側の先頭に 0 を足す（マイクが先に始まったとき）。
    static func prependSilence(to url: URL, seconds: Double) throws -> Bool {
        try RecordingAudio.prependSilence(to: url, seconds: seconds)
        return true
    }
}

/// 落ちた録音を、次の起動で拾い直す。
package enum RecordingRecovery {
    /// 目印の残っている録音の見出しを直し、ミックスと補助ファイルを作って返す（ずれは 0 とみなす）。
    /// 書き込みが 30 秒以内にあった録音は、まだ録っている途中かもしれないので飛ばす。
    package static func recover(in directory: URL, now: Date = Date()) -> [FinishedRecording] {
        scan(in: directory, now: now).recordings
    }

    package struct Scan: Sendable {
        package var recordings: [FinishedRecording] = []
        package var deferred: [String: Date] = [:]
    }

    /// 再検査は起動時に見送った未更新の録音だけに限る。新しい録音は拾わない。
    package static func scan(in directory: URL, now: Date = Date(), retry: [String: Date]? = nil) -> Scan {
        let fileManager = FileManager.default
        var deferred: [String: Date] = [:]
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return Scan() }
        let recordings = names.sorted().compactMap { marker -> FinishedRecording? in
            guard let (name, files) = RecordingFiles.marked(by: marker, in: directory) else { return nil }
            if let retry, retry[marker] == nil { return nil }
            guard let lease = try? FileLease(at: files.marker, create: false) else { return nil }
            defer { withExtendedLifetime(lease) {} }
            let modified = [files.app, files.mic].compactMap {
                (try? fileManager.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
            }.max()
            guard let modified else { return nil }
            if let retry, retry[marker] != modified { return nil }
            let saved = RecordingMetadata(contentsOf: files.meta)
            if saved == nil && now.timeIntervalSince(modified) < 30 {
                deferred[marker] = modified
                return nil
            }
            // 旧版の空の目印には、再試行でも同じIDを使えるように一度だけ書き込む。
            guard let data = try? Data(contentsOf: files.marker) else { return nil }
            let id: UUID
            if data.isEmpty {
                id = UUID()
                do { try SecureFile.write(Data(id.uuidString.utf8), to: files.marker) } catch { return nil }
            } else {
                guard let parsed = UUID(uuidString: String(decoding: data, as: UTF8.self)) else { return nil }
                id = parsed
            }
            if saved == nil {
                for url in [files.app, files.mic] where fileManager.fileExists(atPath: url.path) {
                    _ = try? WAVRepair.repair(url)
                }
            }
            let metadata =
                saved
                ?? RecordingMetadata(
                    title: name, appName: "Recovered", startedAt: modified, stoppedAt: modified,
                    micDelaySeconds: 0, files: files)
            do {
                if !fileManager.fileExists(atPath: files.mix.path) {
                    try RecordingRecovery.writeMix(files: files, micDelay: metadata.micDelaySeconds)
                }
                if saved == nil { try metadata.write(to: files.meta) }
            } catch {
                return nil
            }
            return FinishedRecording(
                id: id, files: files, metadata: metadata, warnings: ["Recovered after an unexpected stop"])
        }
        return Scan(recordings: recordings, deferred: deferred)
    }

    /// 2 本からミックスを作って書く（一時ファイルに書いてから置き換える）。
    static func writeMix(files: RecordingFiles, micDelay: Double) throws {
        try RecordingAudio.mix(app: files.app, mic: files.mic, output: files.mix, micDelay: micDelay)
    }
}
