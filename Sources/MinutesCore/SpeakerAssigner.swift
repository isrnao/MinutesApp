import Foundation

/// 文字起こしの行に話者を当てる。
package enum SpeakerAssigner {
    /// 2 本の行を 1 本にまとめる。
    /// 相手側は `SpeakerLabel.otherSide`、マイク側は `micLabel`。マイク側は `micDelay` だけ後ろへずらしてから、開始の順に並べる。
    package static func mergeTracks(
        remote: [TranscriptSegment],
        local: [TranscriptSegment],
        micDelay: Double,
        micLabel: String
    ) -> [TranscriptSegment] {
        var app = remote
        var mic = micDelay != 0 ? local.map { $0.shifted(by: micDelay) } : local
        for index in app.indices {
            app[index].track = .remote
            app[index].speaker = SpeakerLabel.otherSide
        }
        for index in mic.indices {
            mic[index].track = .local
            mic[index].speaker = micLabel
        }
        return stableSortedByStart(app + mic)
    }

    /// 行ごとに、時刻の重なりが最も長い区間の話者を当てる（同じ長さなら先の区間）。
    /// 重なりが無ければ、最も近い区間の話者。名前は `names[ラベル] ?? ラベル`。
    package static func assign(
        _ segments: [TranscriptSegment],
        diarization: Diarization,
        names: [String: String]
    ) -> [TranscriptSegment] {
        let turns = diarization.turns
        // 各位置までで終了が最も遅い区間。同じ終了なら先の区間を保つ。
        // 同時発話があるため、開始順でも終了順とは限らない。
        var latest: [Int] = []
        latest.reserveCapacity(turns.count)
        var sorted = true
        for i in turns.indices {
            if i > 0, turns[i].start < turns[i - 1].start { sorted = false }
            if let previous = latest.last, turns[previous].end >= turns[i].end {
                latest.append(previous)
            } else {
                latest.append(i)
            }
        }

        return segments.map { segment in
            var best = segment
            var bestOverlap = 0.0
            var nearestGap = Double.infinity
            var first = 0
            if sorted {
                // 重なる可能性のある最初の区間を二分探索。手前は最も近い1件だけが候補。
                var upper = turns.count
                while first < upper {
                    let mid = (first + upper) / 2
                    if turns[latest[mid]].end <= segment.start {
                        first = mid + 1
                    } else {
                        upper = mid
                    }
                }
                if first > 0 {
                    let previous = turns[latest[first - 1]]
                    nearestGap = segment.start - previous.end
                    best.speaker = names[previous.speaker] ?? previous.speaker
                }
            }
            for turn in turns[first...] {
                let overlap = min(segment.end, turn.end) - max(segment.start, turn.start)
                if overlap > bestOverlap {
                    bestOverlap = overlap
                    best.speaker = names[turn.speaker] ?? turn.speaker
                } else if bestOverlap == 0 {
                    let gap = max(0, turn.start - segment.end, segment.start - turn.end)
                    if gap < nearestGap {
                        nearestGap = gap
                        best.speaker = names[turn.speaker] ?? turn.speaker
                    }
                }
                // 後方で最も近い候補も調べてから打ち切る。
                if sorted, turn.start >= segment.end { break }
            }
            if best.speaker.isEmpty { best.speaker = SpeakerLabel.unidentified }
            return best
        }
    }

    /// 同じ話者で、間が `maxGap` 以下の続く行を、半角スペースでつないで 1 行にする。
    package static func mergeConsecutive(
        _ segments: [TranscriptSegment],
        maxGap: Double = Tuning.mergeSameSpeakerGap
    ) -> [TranscriptSegment] {
        guard var current = segments.first else { return [] }
        var merged: [TranscriptSegment] = []
        for segment in segments.dropFirst() {
            if segment.speaker == current.speaker, segment.start - current.end <= maxGap {
                current.end = segment.end
                current.text = joined(current.text, segment.text)
            } else {
                merged.append(current)
                current = segment
            }
        }
        merged.append(current)
        return merged
    }

    /// 2 つの行をつなぐ。英数字どうしの間だけ半角スペースを入れ、日本語の文字の間には入れない。
    /// 行は 0.35 秒の間で細かく切るので、いつもスペースを入れると語の途中が離れる。
    package static func joined(_ first: String, _ second: String) -> String {
        guard let last = first.unicodeScalars.last, let next = second.unicodeScalars.first else {
            return first + second
        }
        let isASCIIWord = { (scalar: Unicode.Scalar) in scalar.isASCII && CharacterSet.alphanumerics.contains(scalar) }
        return isASCIIWord(last) && isASCIIWord(next) ? first + " " + second : first + second
    }

    /// 議事録から外した話者の行に付ける、内側だけの印（名前には現れない制御文字）。
    static let excludedMarker = "\u{1}excluded"

    /// 話者分離の結果の形。2 本の録音では、片方の話者分離が失敗しても、もう片方の行には話者を当てる。
    package enum Topology: Sendable {
        case single(Diarization)
        /// 2 本とも話者分離できた。どちらもラベルに前置きが無い（どちらの音声かを付ける前）もの。
        case bothSides(remote: Diarization, local: Diarization)
        case remoteOnly(Diarization)
        case localOnly(Diarization)
    }

    /// 行に話者を当てて、同じ人の続く行をまとめる。
    ///
    /// - Parameters:
    ///   - segments: `.single` なら話者の無い行。2 本なら `mergeTracks` の結果（話者が `SpeakerLabel.otherSide`・`micLabel`）。
    ///   - names: ラベルから名前へ。2 本の録音では、キーにどちらの音声かの前置きが付いたもの。1 本のときは前置きの無いもの。
    ///     片側だけのときは、保存済みの前置きなしキーもその側の話者として受ける。
    ///   - excluded: 議事録から外すラベル（`names` と同じキー）。その話者の行は、同じ人の行をまとめる前に除く
    ///     （外した行が、ほかの人の話の途中に割り込まなくなる）。
    package static func label(
        _ segments: [TranscriptSegment],
        topology: Topology,
        names rawNames: [String: String],
        micLabel: String,
        excluded: Set<String> = []
    ) -> [TranscriptSegment] {
        var names = rawNames
        for label in excluded { names[label] = excludedMarker }
        func splitTracks() -> (app: [TranscriptSegment], mic: [TranscriptSegment], unknown: [TranscriptSegment]) {
            var app: [TranscriptSegment] = []
            var mic: [TranscriptSegment] = []
            var unknown: [TranscriptSegment] = []
            for line in segments {
                // 旧形式の行は話者名で見分ける。両側の表示名が同じ場合、除外指定があれば音源不明の行は残さない。
                switch line.track {
                case .remote: app.append(line)
                case .local: mic.append(line)
                case nil where micLabel != SpeakerLabel.formerOtherSide:
                    if line.speaker == SpeakerLabel.formerOtherSide { app.append(line) } else { mic.append(line) }
                default:
                    if excluded.isEmpty { unknown.append(line) }
                }
            }
            return (app, mic, unknown)
        }
        let labeled: [TranscriptSegment]
        switch topology {
        case .bothSides(let remote, let local):
            let input = splitTracks()
            let app = assign(input.app, diarization: remote, names: unprefixed(names, .remote))
            let mic = assign(input.mic, diarization: local, names: unprefixed(names, .local))
            labeled = stableSortedByStart(app + mic + input.unknown)
        case .remoteOnly(let remote):
            let (app, mic, unknown) = splitTracks()
            labeled = stableSortedByStart(
                assign(app, diarization: remote, names: unprefixed(names, .remote, allowUnprefixed: true)) + mic
                    + unknown)
        case .localOnly(let local):
            let (app, mic, unknown) = splitTracks()
            labeled = stableSortedByStart(
                assign(mic, diarization: local, names: unprefixed(names, .local, allowUnprefixed: true)) + app
                    + unknown)
        case .single(let diarization): labeled = assign(segments, diarization: diarization, names: names)
        }
        return mergeConsecutive(labeled.filter { $0.speaker != excludedMarker })
    }

    /// 前置きの付いたキーのうち、片側のものだけを前置きを外して返す。
    /// 片側だけのときは、保存済みの前置きなしキーも同じ側として受け、正式ラベルがあればそちらを優先する。
    private static func unprefixed(
        _ names: [String: String], _ side: SpeakerKey.Side, allowUnprefixed: Bool = false
    ) -> [String: String] {
        var result: [String: String] = [:]
        if allowUnprefixed {
            for (label, name) in names {
                let key = SpeakerKey(encoded: label)
                guard key.side == .single else { continue }
                result[key.id] = name
            }
        }
        for (label, name) in names {
            let key = SpeakerKey(encoded: label)
            guard key.side == side else { continue }
            result[key.id] = name
        }
        return result
    }

    /// 開始の順に並べる。同じ開始なら元の順を保つ。
    package static func stableSortedByStart(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.enumerated()
            .sorted {
                $0.element.start != $1.element.start ? $0.element.start < $1.element.start : $0.offset < $1.offset
            }
            .map(\.element)
    }
}
