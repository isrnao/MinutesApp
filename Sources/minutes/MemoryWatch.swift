import Foundation
import MinutesPipeline

/// `minutes memwatch --pid <番号> [--interval <秒>] [--trace]`: ほかのプロセスの footprint を外から測り、最大を出す。
/// `--trace` を付けると、測るたびに「経過秒<TAB>footprint のバイト数」を標準エラーに出す（どの段階でピークかを見るため）。
/// ほかのプロセスのメモリを外から測る道具。対象が終わるか、SIGINT・SIGTERM で止まる。
enum MemoryWatch {
    static func run(_ arguments: [String]) async {
        var pid: pid_t?
        var interval = 0.5
        let trace = arguments.contains("--trace")
        let options = arguments.filter { $0 != "--trace" }
        var index = 0
        while index + 1 < options.count {
            switch options[index] {
            case "--pid": pid = pid_t(options[index + 1])
            case "--interval": interval = Double(options[index + 1]) ?? interval
            default: break
            }
            index += 2
        }
        guard let pid else { fail("--pid が要ります。", code: 64) }

        let state = WatchState()
        for signalNumber in [SIGINT, SIGTERM] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { state.finish() }
            source.resume()
            state.keep(source)
        }
        let start = ContinuousClock.now
        while !state.isFinished, isAlive(pid) {
            guard let snapshot = ProcessMemory.snapshot(pid: pid) else { break }
            state.record(snapshot.current)
            if trace {
                let elapsed = (ContinuousClock.now - start).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                FileHandle.standardError.write(Data(String(format: "%.1f\t%llu\n", seconds, snapshot.current).utf8))
            }
            try? await Task.sleep(for: .milliseconds(Int(interval * 1_000)))
        }
        print(#"{"pid":\#(pid),"maxFootprintBytes":\#(state.maximum),"samples":\#(state.count)}"#)
        exit(0)
    }

    /// 動いているか。終わって親に回収されていないプロセス（ゾンビ）は、動いていないとみなす。
    private static func isAlive(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status != UInt32(SZOMB)
    }
}

/// 測った値。シグナルの処理（メインのキュー）と測る処理の両方から触るので、ロックで守る。
final class WatchState: @unchecked Sendable {
    // @unchecked Sendable: 中の値はすべて `lock` の中でだけ読み書きする。
    private let lock = NSLock()
    private var finished = false
    private var max: UInt64 = 0
    private var samples = 0
    private var sources: [any DispatchSourceSignal] = []

    var isFinished: Bool { lock.withLock { finished } }
    var maximum: UInt64 { lock.withLock { max } }
    var count: Int { lock.withLock { samples } }

    func record(_ value: UInt64) {
        lock.withLock {
            max = Swift.max(max, value)
            samples += 1
        }
    }

    func finish() { lock.withLock { finished = true } }
    func keep(_ source: any DispatchSourceSignal) { lock.withLock { sources.append(source) } }
}
