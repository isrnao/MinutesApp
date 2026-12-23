import FluidAudio

/// FluidAudio がネットからモデルを取りに行かないようにする保険。
///
/// 本筋は、取得の経路を持たない読み込み口（`Nemotron3Models.load(config:directory:)` など）だけを使うこと。
/// それでも取得の部品（`ModelHub`）に届いたときに、ネットに出ずに例外で止まるようにする。
package enum OfflineGuard {
    /// 起動時に 1 回だけ呼ぶ。`ModelHub.offlineMode` は同期の無い static な値なので、
    /// ほかの処理を始める前（部品を組み立てる所）で呼ぶ。
    package static func enable() {
        ModelHub.offlineMode = true
    }

    package static var isEnabled: Bool { ModelHub.offlineMode }
}
