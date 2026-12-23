import Foundation

/// アプリを開き直す。画面収録の許可は、起動中のアプリには反映されないことがあるため。
package enum AppRelauncher {
    /// 今のアプリが終わるのを待ってから開く。2 つが同時に動いて、処理一覧を取り合わないようにする。
    /// 終わらないまま時間が過ぎたら、何もしない。
    private static let script = """
        n=0
        while kill -0 "$1" 2>/dev/null; do
            n=$((n + 1))
            [ "$n" -gt "$4" ] && exit 1
            sleep 0.1
        done
        exec "$3" "$2"
        """

    /// 待つ役のプロセスを始める。呼んだ側は、このあと自分を終了する。
    @discardableResult
    package static func schedule(
        app: URL, after pid: pid_t = ProcessInfo.processInfo.processIdentifier, opener: String = "/usr/bin/open",
        attempts: Int = 300
    ) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "relaunch", String(pid), app.path, opener, String(attempts)]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }
}
