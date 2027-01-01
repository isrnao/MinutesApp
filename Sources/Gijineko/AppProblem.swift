import Foundation

/// 利用者が直すまでメニューに残す問題（並びはメニューに出す順）。録音の許可の不足は `AppModel.permissionProblem` が持つ。
enum AppProblem: CaseIterable {
    case outputFolderMissing
    case outputFolderUnusable
    case speechModelMissing
    case builtInTemplateUnreadable
    case customTemplateUnreadable
    case queueUnavailable
    case queueNotSaved
    case recordingHeld
    case recordingNotQueued
    case recordingNotStarted
    case meetingAudioMissing
    case meetingAudioRebuildFailed
    case microphoneRebuildFailed
    case recordingNotSaved
    case storageLow
    case systemTooOld

    var message: String {
        switch self {
        case .outputFolderMissing: "議事録の保存先が未設定です"
        case .outputFolderUnusable: "議事録の保存先を使用できません"
        case .speechModelMissing: "文字起こしのモデルが見つかりません。録音は保管します"
        case .builtInTemplateUnreadable: "標準テンプレートを読めません"
        case .customTemplateUnreadable: "テンプレートを読めません。録音は保管済みです"
        case .queueUnavailable: "処理一覧を読み書きできません。録音は作業フォルダに残します"
        case .queueNotSaved: "処理一覧を保存できません。空き容量を確認して再起動してください"
        case .recordingHeld: "録音を保管しました。設定が済むと処理します"
        case .recordingNotQueued: "録音は作業フォルダにあります。空き容量を確認して再起動してください"
        case .recordingNotStarted: "録音を開始できませんでした"
        case .meetingAudioMissing: "相手の音がまだ届いていません。録音の許可を確認してください"
        case .meetingAudioRebuildFailed: "相手側の録音を再開できません"
        case .microphoneRebuildFailed: "マイクの録音を再開できません"
        case .recordingNotSaved: "録音をディスクに書き込めません。空き容量を確認してください"
        case .storageLow: "空き容量が残りわずかです。録音が途中で欠けることがあります"
        case .systemTooOld: "録音には macOS 14.2 以降が必要です"
        }
    }

    /// 直せる設定があるときだけ、開くボタンを出す。
    var action: (title: String, pane: SettingsPane)? {
        switch self {
        case .outputFolderMissing, .outputFolderUnusable: ("保存先を設定…", .general)
        case .speechModelMissing: ("モデルを設定…", .models)
        case .meetingAudioMissing: ("アクセス許可を設定…", .general)
        case .builtInTemplateUnreadable, .customTemplateUnreadable: ("テンプレートを設定…", .minutes)
        case .queueUnavailable, .queueNotSaved, .recordingHeld, .recordingNotQueued, .recordingNotStarted,
            .meetingAudioRebuildFailed, .microphoneRebuildFailed, .recordingNotSaved, .storageLow, .systemTooOld:
            nil
        }
    }
}
