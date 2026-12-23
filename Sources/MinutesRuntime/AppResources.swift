import Foundation

/// 同梱リソースの場所。アプリ内の子プロセスは SwiftPM のリソース探索に頼らず、同じ署名対象のファイルを使う。
enum AppResources {
    static var directory: URL {
        let main = Bundle.main
        if main.bundleURL.pathExtension == "app", let url = main.resourceURL { return url }
        if let binary = main.executableURL, binary.lastPathComponent == "minutes-asr" {
            return binary.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
        }
        // SwiftPM の開発用パスへのフォールバックを配布版 CLI で使わない。
        if let binary = main.executableURL, binary.lastPathComponent == "minutes" {
            return binary.deletingLastPathComponent().appendingPathComponent("MinutesApp_MinutesRuntime.bundle")
        }
        #if DEBUG
            return Bundle.module.resourceURL ?? Bundle.module.bundleURL
        #else
            // Bundle.module はビルドした Mac のフォルダ名を実行ファイルに埋め込むため、配布版では参照しない。
            return main.bundleURL.appendingPathComponent("MinutesApp_MinutesRuntime.bundle")
        #endif
    }
}
