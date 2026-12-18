import AppKit
import Foundation
@preconcurrency import UserNotifications

@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    private var browserBundleId: String

    init(browserBundleId: String = AppConfig.defaultBrowserBundleId) {
        self.browserBundleId = browserBundleId
        super.init()
    }

    func updateBrowserBundleId(_ bundleId: String) {
        self.browserBundleId = bundleId
    }

    func configure() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error {
                fputs("[GmailNotifier] Notification permission error: \(error.localizedDescription)\n", stderr)
            } else if !granted {
                fputs("[GmailNotifier] Notification permission not granted; enable it in System Settings > Notifications > Gmail Notifier\n", stderr)
            }
        }
    }

    func notify(mail: MailSummary, soundEnabled: Bool) {
        let content = UNMutableNotificationContent()
        content.title = mail.from
        content.subtitle = mail.accountEmail
        content.body = mail.subject.isEmpty ? "(No subject)" : mail.subject
        content.sound = soundEnabled ? .default : nil
        content.threadIdentifier = mail.accountEmail
        content.userInfo = [
            "url": MIMEParser.gmailWebURL(accountEmail: mail.accountEmail, messageId: mail.messageId).absoluteString,
        ]

        let identifier = "\(mail.accountEmail)-\(mail.uid)-\(UUID().uuidString)"
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                fputs("[GmailNotifier] Failed to schedule notification: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    func notifyInfo(title: String, subtitle: String, body: String, url: URL? = nil, soundEnabled: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.sound = soundEnabled ? .default : nil
        if let url {
            content.userInfo = ["url": url.absoluteString]
        }

        let request = UNNotificationRequest(
            identifier: "info-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                fputs("[GmailNotifier] Failed to schedule info notification: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    func sendTestNotification(
        accountEmail: String,
        soundEnabled: Bool,
        onPermissionDenied: @escaping @MainActor () -> Void
    ) {
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .denied {
                onPermissionDenied()
                return
            }

            let content = UNMutableNotificationContent()
            content.title = "Gmail Notifier Test"
            content.subtitle = accountEmail
            content.body = "Click this notification to open \(accountEmail) in Gmail Web."
            content.sound = soundEnabled ? .default : nil
            content.threadIdentifier = accountEmail
            content.userInfo = [
                "url": MIMEParser.gmailWebURL(accountEmail: accountEmail, messageId: nil).absoluteString,
            ]

            let request = UNNotificationRequest(
                identifier: "test-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            do {
                try await center.add(request)
            } catch {
                fputs("[GmailNotifier] Failed to send test notification: \(error.localizedDescription)\n", stderr)
                onPermissionDenied()
            }
        }
    }

    func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func openInBrowser(_ url: URL) {
        let targetBundleId = browserBundleId
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: targetBundleId) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { _, error in
                if let error {
                    fputs("[GmailNotifier] Failed to open \(targetBundleId): \(error.localizedDescription)\n", stderr)
                    Task { @MainActor in
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let urlString = response.notification.request.content.userInfo["url"] as? String
        Task { @MainActor in
            if let urlString, let url = URL(string: urlString) {
                self.openInBrowser(url)
            }
            completionHandler()
        }
    }
}
