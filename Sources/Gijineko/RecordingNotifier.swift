import Foundation
import MinutesPipeline
import Observation
import UserNotifications

/// 自動で録音を始めたこと（その場で「録音を停止して削除」を選べる）と、議事録の完成を知らせる。会議名は出さない。
@Observable
final class RecordingNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// 通知を許可していない。録音中の印と「録音を停止して削除」は、メニューにも出す。
    private(set) var isDenied = false
    /// 「録音を停止して削除」が選ばれた録音の ID。
    @ObservationIgnored var onDecline: ((UUID) -> Void)?
    /// 完成の通知が押された。前の起動で出した通知なら nil。
    @ObservationIgnored var onOpen: ((FinishedMeeting?) -> Void)?
    /// 完成を知らせた会議。ファイルの場所には会議名が入るので、通知センターには渡さず、ここで持つ。
    @ObservationIgnored private var completed: [UUID: FinishedMeeting] = [:]

    nonisolated private static let category = "recordingStarted"
    nonisolated private static let decline = "decline"
    nonisolated private static let recordingID = "recordingID"
    nonisolated private static let completedID = "completedID"

    /// アプリの形に組み立てていない実行ファイルでは、通知センターを使うと落ちる。
    @ObservationIgnored private var center: UNUserNotificationCenter? {
        Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil
    }

    func start() {
        guard let center else { return }
        center.delegate = self
        let decline = UNNotificationAction(identifier: Self.decline, title: "録音を停止して削除", options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.category, actions: [decline], intentIdentifiers: [])
        ])
    }

    /// 自動録音を有効にしたときと、手動の録音を始めたときに尋ねる（決まっていれば macOS は何も出さない）。
    func requestPermission() async {
        _ = try? await center?.requestAuthorization(options: [.alert])
        await refresh()
    }

    func refresh() async {
        guard let center else { return }
        let denied = await center.notificationSettings().authorizationStatus == .denied
        if denied != isDenied { isDenied = denied }
    }

    func recordingStarted(_ id: UUID, appName: String) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "会議の録音を始めました"
        content.body = "\(appName) の音とマイクを録音しています。参加者の同意を得てください。"
        content.categoryIdentifier = Self.category
        content.userInfo = [Self.recordingID: id.uuidString]
        center.add(UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil))
    }

    /// 取り消せる時間が過ぎたか、録音が終わった。
    func withdraw(_ id: UUID) {
        center?.removeDeliveredNotifications(withIdentifiers: [id.uuidString])
    }

    /// 議事録ができた。できなかった会議では何も出さない。
    func minutesCompleted(_ meeting: FinishedMeeting) {
        guard let center, let body = meeting.completionNotice else { return }
        completed[meeting.id] = meeting
        let content = UNMutableNotificationContent()
        content.title = "議事録ができました"
        content.body = body
        content.userInfo = [Self.completedID: meeting.id.uuidString]
        center.add(
            UNNotificationRequest(identifier: Self.completedRequest(meeting.id), content: content, trigger: nil))
    }

    /// メニューから開いたら、残っている完成の通知を消す。
    func withdrawCompletion(_ id: UUID) {
        guard completed.removeValue(forKey: id) != nil else { return }
        center?.removeDeliveredNotifications(withIdentifiers: [Self.completedRequest(id)])
    }

    /// 議事録をゴミ箱へ移したら、その完成の通知も消す。
    func withdrawCompletion(of document: URL) {
        for id in completed.values.filter({ $0.isDocument(at: document) }).map(\.id) { withdrawCompletion(id) }
    }

    /// 録音の開始の通知と、同じ ID で消し合わないようにする。
    private static func completedRequest(_ id: UUID) -> String { "completed-\(id.uuidString)" }

    // MARK: - UNUserNotificationCenterDelegate（メインスレッドの外から呼ばれうる）

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        if response.actionIdentifier == Self.decline, let id = Self.id(info[Self.recordingID]) {
            Task { @MainActor in self.onDecline?(id) }
        } else if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
            let id = Self.id(info[Self.completedID])
        {
            Task { @MainActor in self.onOpen?(self.completed.removeValue(forKey: id)) }
        }
        completionHandler()
    }

    nonisolated private static func id(_ value: Any?) -> UUID? { (value as? String).flatMap(UUID.init(uuidString:)) }
}
