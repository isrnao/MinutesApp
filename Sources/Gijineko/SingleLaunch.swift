import AppKit
import MinutesPipeline

/// 同じデータのフォルダを使うアプリを、同時に 2 つ動かさない。
///
/// macOS は、場所の違う同じアプリ（更新の前と後など）を並べて起動できる。両方が処理の一覧や声の記録を書くと、
/// 片方の変更が消え、同じ会議を 2 回録る。
enum SingleLaunch {
    nonisolated enum Outcome {
        /// 返したロックを、アプリが終わるまで持つ。
        case first(FileLease)
        case alreadyRunning
        /// ロックのファイルを作れない。データのフォルダを使えないときなので、起動してから案内に任せる。
        case unknown
    }

    /// - Parameter patience: 使用中のときに待つ長さ。入れ替えた直後の起動では、前のアプリがまだ終わりきっていないことがある。
    nonisolated static func claim(_ folder: URL, patience: Duration = .seconds(5)) -> Outcome {
        let file = folder.appendingPathComponent("app.lock")
        let deadline = ContinuousClock.now + patience
        while true {
            do {
                if let lease = try FileLease(at: file, create: true) { return .first(lease) }
            } catch {
                return .unknown
            }
            guard ContinuousClock.now < deadline else { return .alreadyRunning }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// すでに動いていることを伝えて終わる。まだアプリの画面を作っていないので、自分で前面に出す。
    static func explainAndQuit() -> Never {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "議事ねこはすでに起動しています"
        alert.informativeText = "メニューバーのアイコンから操作してください。別の版に替えるときは、先にそのメニューで「終了」を選びます。"
        alert.runModal()
        exit(0)
    }
}
