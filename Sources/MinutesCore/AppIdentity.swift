import Foundation

/// アプリの名前と置き場所。ほかのアプリの設定やデータと混ざらないよう、すべて分ける。
package enum AppIdentity {
    package static let displayName = "議事ねこ"
    /// ログの名前に使う。アプリでは Info.plist の識別子（配り方で変わる）、コマンド版では既定の値になる。
    package static let bundleIdentifier = Bundle.main.bundleIdentifier ?? "local.llm-minutes.app"
    package static let version = "0.1.0"

    /// アプリのデータの場所（ジョブの一覧・声の記録・処理の記録）。
    /// テストでは使わず、一時フォルダを外から渡す。
    package static func defaultDataDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // 以前のコードネームのまま残す。変えると、既存の用語集・話者・モデルを読めなくなる。
        return base.appendingPathComponent("MinutesApp", isDirectory: true)
    }
}

extension Duration {
    /// GCD の待ち時間に渡す形（ナノ秒）。
    package var dispatchInterval: DispatchTimeInterval {
        let parts = components
        return .nanoseconds(Int(parts.seconds * 1_000_000_000 + parts.attoseconds / 1_000_000_000))
    }
}

/// モデルに渡す音声の決まり。どのモデルも 16kHz・モノラル・Float を受け取る。
package enum ModelAudio {
    package static let sampleRate = 16_000
}
