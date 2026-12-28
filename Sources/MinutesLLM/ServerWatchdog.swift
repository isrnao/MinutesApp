import Darwin
import Foundation
import MinutesCore
import os

/// アプリが先に終わったとき、残ったサーバーを止める見張り役。
///
/// 強制終了や異常終了では、アプリの中の後始末は動かない。そこで外に `/bin/sh` を1つ置き、パイプの終わりを待たせる。
/// 書き口はこのアプリだけが持つので、どんな終わり方でも、アプリが消えると終わりが届く。
/// 文字起こしの子（`HaasWorker`）は、標準入力の終わりで自分から終わるので要らない。
struct ServerWatchdog {
    /// 引数は、サーバーの番号と、終了の合図から強制終了までに待つ回数（0.1 秒ごと）。
    private static let script = """
        while read -r _; do :; done
        kill -TERM "$1" 2>/dev/null || exit 0
        n=0
        while kill -0 "$1" 2>/dev/null; do
            n=$((n + 1))
            if [ "$n" -gt "$2" ]; then
                kill -KILL "$1" 2>/dev/null
                exit 0
            fi
            sleep 0.1
        done
        """

    let process: Process
    /// 書き口。何も書かない。持ち続けることが「アプリは動いている」の印になる。
    let lifeline: FileHandle

    /// サーバーを起動した直後に始める。
    init(server: pid_t, terminateGrace: Duration = Tuning.llmServerTerminateGrace) throws {
        let pipe = Pipe()
        // ほかの子に書き口が渡ると、アプリが消えても終わりが届かない。
        guard fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", Self.script, "server-watchdog", String(server), String(Int(terminateGrace / .milliseconds(100))),
        ]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        lifeline = pipe.fileHandleForWriting
    }

    /// サーバーを止め終えたら呼ぶ。先に見張り役を止めてから書き口を閉じる
    /// （逆にすると、終わったサーバーの番号へ合図を送る）。
    func dismiss() {
        if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        try? lifeline.close()
    }
}
