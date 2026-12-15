import AppKit
import UserNotifications

/// System notifications about agents, one per workspace at a time.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    var onOpen: ((_ workspace: String) -> Void)?
    private let center = UNUserNotificationCenter.current()
    private var asked = false

    override init() {
        super.init()
        center.delegate = self
    }

    func post(workspace: String, title: String, body: String) {
        let send = { [center] in
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = ["workspace": workspace]
            // The same identifier replaces the previous one instead of piling up.
            center.add(UNNotificationRequest(identifier: workspace, content: content, trigger: nil))
        }
        guard !asked else { return send() }
        asked = true
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in if ok { send() } }
    }

    func clear(workspace: String) {
        guard asked else { return }
        center.removeDeliveredNotifications(withIdentifiers: [workspace])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler done: @escaping () -> Void
    ) {
        if let id = response.notification.request.content.userInfo["workspace"] as? String {
            DispatchQueue.main.async { [weak self] in
                NSApp.activate(ignoringOtherApps: true)
                self?.onOpen?(id)
            }
        }
        done()
    }

    /// Only posted for workspaces that are not on screen, so show them always.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void
    ) { done([.banner, .sound]) }
}
