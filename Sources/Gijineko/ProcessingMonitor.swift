import AVFoundation
import MinutesCore
import MinutesPipeline
import MinutesRuntime
import Observation

/// 表示中のジョブだけを追跡する。タイマーと所要時間の補正は録音の状態から独立させる。
/// 表示の値は、順番待ちの 1 回分の様子（`JobQueue.Progress`）からまとめて作る。
@Observable
final class ProcessingMonitor {
    /// メニューに出す文。文が変わったときだけ書き換え、開いているメニューを 2 秒ごとに作り直さない。
    private(set) var summary = ProcessingSummary(progress: nil, queued: 0, awaitingNames: 0, busy: false)
    /// 動いているジョブの進み具合（アイコンの絵）。話者の確認を待っているだけなら nil。
    private(set) var progress: ProcessingProgress?
    /// 話者の確認を待っている会議の数。
    private(set) var awaitingNames = 0
    /// 動いているジョブか、順番を待つジョブがある。
    private(set) var busy = false
    @ObservationIgnored private var queueProgress: JobQueue.Progress?
    @ObservationIgnored private var estimator = ProcessingEstimator()
    /// ジョブごとの音声の長さ（秒）。1 回だけ読む。
    @ObservationIgnored private var audioSeconds: [UUID: Double] = [:]
    @ObservationIgnored private var progressTicker: Task<Void, Never>?
    /// 読み直しの通し番号。重なったときに、先に始めた古い様子で上書きしない。
    @ObservationIgnored private var refreshCount = 0

    /// この Mac でかかった時間で、見込みを補正し直す。
    func reloadEstimator(from directory: URL) async {
        let url = PipelineConfiguration.stageTimingURL(in: directory)
        let samples = await Task.detached(priority: .utility) {
            ProcessingTimeLog.samples(ProcessingTimeLog.read(url))
        }.value
        estimator = ProcessingEstimator(history: samples)
    }

    func refresh(from queue: JobQueue) async {
        refreshCount += 1
        let current = refreshCount
        let progress = await queue.progress
        let jobs = [progress.running?.job].compactMap { $0 } + progress.awaitingNames
        let active = Set(jobs.map(\.id))
        audioSeconds = audioSeconds.filter { active.contains($0.key) }
        for job in jobs where audioSeconds[job.id] == nil {
            let audio = job.audio
            let seconds = await Task.detached(priority: .utility) { Self.duration(of: audio) }.value
            audioSeconds[job.id] = seconds ?? job.transcriptEnd ?? 0
        }
        guard current == refreshCount else { return }
        queueProgress = progress
        updateProcessing()
    }

    /// 経過した時間から、表示を作り直す。
    private func updateProcessing() {
        guard let queueProgress else { return }
        let progress = queueProgress.running.map { running in
            estimator.progress(
                .running(running.stage, elapsed: Date().timeIntervalSince(running.since)),
                audioSeconds: audioSeconds[running.job.id] ?? 0)
        }
        let waiting = queueProgress.awaitingNames.count
        let busy = progress != nil || queueProgress.queued > 0
        let summary = ProcessingSummary(
            progress: progress, queued: queueProgress.queued, awaitingNames: waiting, busy: busy)
        if summary != self.summary { self.summary = summary }
        if progress != self.progress { self.progress = progress }
        if waiting != awaitingNames { awaitingNames = waiting }
        if busy != self.busy { self.busy = busy }
        if progress != nil { startProgressTicker() } else { stopProgressTicker() }
    }

    private func startProgressTicker() {
        guard progressTicker == nil else { return }
        // 投げたままにする Task: 処理中だけ表示を進める。このモデルが持ち、処理が止まったら stopProgressTicker() で取り消す。
        progressTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Tuning.progressRefreshInterval, tolerance: .seconds(1))
                guard !Task.isCancelled else { return }
                guard let self else { return }
                self.updateProcessing()
            }
        }
    }

    private func stopProgressTicker() {
        progressTicker?.cancel()
        progressTicker = nil
    }

    /// 音声の長さ（秒）。2 本なら長い方（処理の記録の `audioSeconds` と同じ）。見出しだけを読む。
    private nonisolated static func duration(of audio: JobSpec.Audio) -> Double? {
        func seconds(_ url: URL) -> Double? {
            guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return nil }
            return Double(file.length) / file.fileFormat.sampleRate
        }
        switch audio {
        case .single(let url): return seconds(url)
        case .dual(let app, let mic, _): return [seconds(app), seconds(mic)].compactMap { $0 }.max()
        }
    }
}
