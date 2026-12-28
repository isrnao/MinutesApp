import Foundation
import MinutesCore
import MinutesPipeline
import Observation

/// 設定ウインドウのペイン。値は defaults に残すので変えない。
enum SettingsPane: String { case general, recording, minutes, models }

/// 設定（defaults のドメインはバンドル ID）。
@Observable
final class AppSettings {
    private let defaults: UserDefaults

    /// 議事録の出力フォルダ（`protocols/`・`recordings/` を作る所）。未設定なら処理しない。
    private(set) var output: SavedLocation?
    var outputFolder: URL? { output?.url }
    /// 会議を見つけたら自動で録音する。開発中は既定で切る。
    var autoRecord: Bool {
        didSet { defaults.set(autoRecord, forKey: Keys.autoRecord) }
    }
    var watchedApps: Set<MeetingApp> {
        didSet { defaults.set(watchedApps.map(\.rawValue).sorted(), forKey: Keys.watchedApps) }
    }
    /// マイク側の話者名。
    var micLabel: String {
        didSet { defaults.set(micLabel, forKey: Keys.micLabel) }
    }
    /// 議事録のテンプレートとして選んだファイル（読むだけ）。無ければ内蔵を使う。
    private(set) var template: SavedLocation?
    var templatePath: String { template?.url.path ?? "" }
    /// マイク側を議事録に入れるか。聞くだけの会議で、まわりの席の声を入れないときに切る。
    var includeMicrophone: Bool {
        didSet { defaults.set(includeMicrophone, forKey: Keys.includeMicrophone) }
    }
    /// 自分の名前（名前付けで自分の声を覚えさせた名前）。あれば、マイク側でこの声に当たらない話者に「議事録から外す」の案を付ける。
    var ownName: String {
        didSet { defaults.set(ownName, forKey: Keys.ownName) }
    }

    /// 設定ウインドウで最後に開いていたペイン。
    var pane: SettingsPane {
        didSet { defaults.set(pane.rawValue, forKey: Keys.pane) }
    }

    nonisolated private enum Keys {
        static let outputFolder = "outputFolder"
        static let autoRecord = "autoRecord"
        static let watchedApps = "watchedApps"
        static let micLabel = "micLabel"
        static let templatePath = "templatePath"
        static let includeMicrophone = "includeMicrophone"
        static let ownName = "ownName"
        static let pane = "settingsPane"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        output = Self.open(defaults, key: Keys.outputFolder, isDirectory: true)
        template = Self.open(defaults, key: Keys.templatePath, isDirectory: false)
        autoRecord = defaults.bool(forKey: Keys.autoRecord)
        let watched = (defaults.stringArray(forKey: Keys.watchedApps) ?? MeetingApp.allCases.map(\.rawValue))
            .compactMap(MeetingApp.init(rawValue:))
        watchedApps = Set(watched)
        micLabel = defaults.string(forKey: Keys.micLabel) ?? "Me"
        let options = Self.currentJobOptions(defaults)
        includeMicrophone = options.includeMicrophone
        ownName = options.ownName ?? ""
        pane = defaults.string(forKey: Keys.pane).flatMap(SettingsPane.init(rawValue:)) ?? .general
    }

    /// 選択画面で選んだ保存先に替える。
    func chooseOutputFolder(_ url: URL) {
        let folder = SavedLocation(choosing: url)
        folder.save(in: defaults, key: Keys.outputFolder)
        output = folder
    }

    /// 選択画面で選んだテンプレートに替える。nil なら内蔵に戻す。
    func chooseTemplate(_ url: URL?) {
        template = url.map(SavedLocation.init(choosing:))
        if let template {
            template.save(in: defaults, key: Keys.templatePath)
        } else {
            SavedLocation.remove(from: defaults, key: Keys.templatePath)
        }
    }

    /// 使い始めて分かった今の場所と権利に直す。待つ間に選び直されていたら、そちらを残す。
    func updateTemplate(_ old: SavedLocation?, to opened: SavedLocation?) {
        guard let opened, opened != old, template == old else { return }
        opened.save(in: defaults, key: Keys.templatePath)
        template = opened
    }

    /// 選んだ場所を使い始める。場所だけを覚えている前の版の設定には権利を足し、移動していたら今の場所に直す。
    private static func open(_ defaults: UserDefaults, key: String, isDirectory: Bool) -> SavedLocation? {
        guard let saved = SavedLocation(defaults: defaults, key: key, isDirectory: isDirectory) else { return nil }
        let opened = (saved.bookmark == nil ? SavedLocation(choosing: saved.url) : saved).opened()
        if opened != saved { opened.save(in: defaults, key: key) }
        return opened
    }

    /// ジョブのたびに読む設定。処理はメインの外で動くので、defaults から直接読む（defaults はスレッドをまたいで使える）。
    nonisolated static func currentJobOptions(_ defaults: UserDefaults = .standard) -> JobOptions {
        let own = defaults.string(forKey: Keys.ownName)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return JobOptions(
            includeMicrophone: defaults.object(forKey: Keys.includeMicrophone) as? Bool ?? true,
            ownName: own?.isEmpty == false ? own : nil)
    }
}
