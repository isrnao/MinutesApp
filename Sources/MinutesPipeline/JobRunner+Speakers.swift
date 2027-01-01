import Foundation
import MinutesCore

extension JobRunner {
    func diarize(
        _ tracks: [TrackAudio], micDelay: Double, stages: inout [String: Double], warnings: inout [MeetingWarning]
    )
        async throws(Failure) -> LabelingPlan
    {
        guard !tracks.isEmpty else { return .none }
        let results: [Track: Result<Diarization, DiarizationError>]
        do {
            let diarizer = deps.diarizer
            let requested = ContinuousClock.now
            let (wait, batch) = try await deps.gate.withPermit(.diarizationModel) {
                let wait = ContinuousClock.now - requested
                return (wait, try await diarizer.diarizeMeasured(tracks))
            }
            stages["diarizationWait"] = wait.inSeconds
            if let timings = batch.timings {
                stages["nemotronLoad"] = timings.load.inSeconds
                stages["nemotronInference"] = timings.inference.inSeconds
                stages["voiceEmbeddings"] = timings.embeddings.inSeconds
                if let voice = timings.voice {
                    stages["voiceLoad"] = voice.load.inSeconds
                    stages["voicePrepare"] = voice.prepare.inSeconds
                    stages["voiceInference"] = voice.inference.inSeconds
                    stages["voiceFirstInference"] = voice.firstInference?.inSeconds
                    // ここだけは秒ではなく、対象の話者の人数ごとの区切りの数。
                    for (speakers, count) in voice.windows.enumerated() {
                        stages["voiceWindowCount\(speakers)"] = Double(count)
                    }
                }
            }
            results = batch.results
        } catch DiarizationError.cancelled {
            // 取り消しは失敗と分け、議事録へ進まない。
            throw .cancelled
        } catch is CancellationError {
            throw .cancelled
        } catch {
            warnings.append(.diarizationFailed)
            return .none
        }
        // トラック結果の取り消しは、片方だけでもジョブ全体の取り消しにする。
        if results.values.contains(where: { if case .failure(.cancelled) = $0 { true } else { false } }) {
            throw .cancelled
        }
        func success(_ track: Track) -> Diarization? {
            guard case .success(let diarization)? = results[track] else { return nil }
            return diarization
        }
        if let single = success(.single) { return .single(single) }
        // マイク側の区間も、行と同じく micDelay だけ後ろへずらす。
        let remote = success(.remote)
        let local = success(.local)?.shifted(by: micDelay)
        switch (remote, local) {
        case (let remote?, let local?): return .bothSides(remote: remote, local: local)
        case (let remote?, nil): return .remoteOnly(remote)
        case (nil, let local?): return .localOnly(local)
        case (nil, nil):
            warnings.append(.diarizationFailed)
            return .none
        }
    }

    /// 声の特徴が取れた話者を、名前を付けた人の声と照合する。声が無ければ名前付けは要らない。
    func namingRequest(
        for plan: LabelingPlan, jobID: UUID, ownName: String?, warnings: inout [MeetingWarning]
    ) async -> NamingRequest? {
        guard let combined = plan.combined, !combined.embeddings.isEmpty else { return nil }
        let stored: [KnownVoice]
        do {
            stored = try await deps.speakers.load()
        } catch {
            warnings.append(.knownVoicesUnreadable)
            stored = []
        }
        let matches = VoiceMatcher.match(embeddings: combined.embeddings, against: stored)
        return NamingRequest(
            jobID: jobID, labels: matches.keys.sorted(), matches: matches, speakingTimes: combined.speakingTimes,
            suggestedExclusions: Self.suggestedExclusions(
                plan: plan, matches: matches, stored: stored, ownName: ownName))
    }

    /// 自分の声を覚えているときだけ、マイク側で自分の声ではない話者を「議事録から外す」の案にする
    /// （マイクに入るのは、ふつう自分の声だけ。それ以外はまわりの席の声の見込み）。
    /// 名前が付いたかではなく、声の近さで見る。自分の声が 2 つのラベルに分かれたり、相手側に戻って先に名前が付いたりしても、
    /// 自分の発言を外す案にしない（案は、画面を開いたときから選ばれている）。
    static func suggestedExclusions(
        plan: LabelingPlan, matches: [String: VoiceMatcher.Match], stored: [KnownVoice], ownName: String?
    ) -> Set<String> {
        guard let ownName, !ownName.isEmpty,
            stored.contains(where: { $0.name == ownName && !$0.isSynthetic && $0.hasCurrentVoice })
        else { return [] }
        let micLabels = plan.microphoneLabels(matches.keys)
        return Set(micLabels.filter { matches[$0]?.resembles(ownName) != true })
    }

    func learnVoices(
        _ decision: NamingDecision, jobID: UUID,
        combined: Diarization,
        echoLabels: Set<String>,
        warnings: inout [MeetingWarning]
    ) async {
        // エコーの影響ありの会議では、マイク側の声は覚えない（相手の声が混ざっているため）。
        // 議事録から外した話者（まわりの席の声など）の声も覚えない。
        let excluded = echoLabels.union(decision.excluded)
        do {
            let outcome = try await deps.speakers.learn(
                jobID: jobID, mapping: decision.names, embeddings: combined.embeddings,
                speakingTimes: combined.speakingTimes,
                excludedLabels: excluded, now: deps.now())
            if !outcome.unusableVoice.isEmpty { warnings.append(.voicesNotLearned) }
        } catch {
            warnings.append(.knownVoicesNotSaved)
        }
    }

}
