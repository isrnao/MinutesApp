import Darwin

/// プロセスのメモリの使用量。
///
/// `task_info` は `mach_task_self_`（同期の無いグローバル変数）を要り、Swift 6 の検査を通らない。
/// `proc_pid_rusage` なら同じ値（footprint とそのピーク）が取れ、ほかのプロセスも測れる。
package enum ProcessMemory {
    /// 今の footprint と、起動してからのピークの footprint（バイト）。
    package struct Snapshot: Sendable, Equatable {
        package let current: UInt64
        package let peak: UInt64
    }

    /// 指定したプロセス（既定は自分）の値。読めなければ nil。
    package static func snapshot(pid: pid_t = getpid()) -> Snapshot? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        // ピークは間を置いて更新されるので、今の値より小さく出ることがある。大きい方を取る。
        return Snapshot(
            current: usage.ri_phys_footprint,
            peak: max(usage.ri_lifetime_max_phys_footprint, usage.ri_phys_footprint)
        )
    }
}
