import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let stateStore = StateStore()
    private let notificationManager = NotificationManager()

    private var config = AppConfig()
    private var monitors: [String: IMAPAccountMonitor] = [:]
    private var statuses: [String: ConnectionStatus] = [:]
    private var isPaused = false
    private var isSigningIn = false
    private var activeLoopbackServer: LoopbackOAuthServer?
    private var signInTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon()

        notificationManager.configure()
        reloadConfiguration()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reconnectAllMonitors()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        cancelActiveSignIn()
        let currentMonitors = Array(monitors.values)
        monitors.removeAll()
        Task {
            for monitor in currentMonitors {
                await monitor.stop()
            }
        }
    }

    private func reloadConfiguration() {
        do {
            config = try ConfigStore.load()
        } catch {
            fputs("[GmailNotifier] Failed to load config: \(error.localizedDescription)\n", stderr)
            config = AppConfig()
        }

        notificationManager.updateBrowserBundleId(config.browserBundleId)

        let existingMonitors = Array(monitors.values)
        monitors.removeAll()
        statuses.removeAll()

        Task {
            for monitor in existingMonitors {
                await monitor.stop()
            }
        }

        for account in config.accounts {
            let initialStatus: ConnectionStatus = isPaused ? .paused : .connecting
            statuses[account.email] = initialStatus

            let monitor = IMAPAccountMonitor(
                account: account,
                stateStore: stateStore,
                onStatusChange: { [weak self] email, status in
                    Task { @MainActor in
                        self?.handleStatusChange(email: email, status: status)
                    }
                },
                onNewMail: { [weak self] mail in
                    Task { @MainActor in
                        self?.handleNewMail(mail)
                    }
                }
            )
            monitors[account.email] = monitor

            Task {
                if self.isPaused {
                    await monitor.setPaused(true)
                }
                await monitor.start()
            }
        }

        rebuildMenu()
        updateStatusIcon()
    }

    private func handleStatusChange(email: String, status: ConnectionStatus) {
        statuses[email] = status
        rebuildMenu()
        updateStatusIcon()
    }

    private func handleNewMail(_ mail: MailSummary) {
        guard !isPaused else { return }
        notificationManager.notify(mail: mail, soundEnabled: config.soundEnabled)
    }

    private func reconnectAllMonitors() {
        guard !isPaused else { return }
        for monitor in monitors.values {
            Task {
                await monitor.triggerReconnect()
            }
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let hasFailure = statuses.values.contains { status in
            if case .authFailed = status { return true }
            return false
        }
        let image = NSImage(named: "Menu")
        image?.size = NSSize(width: 20, height: 20)
        image?.isTemplate = false
        button.image = image
        button.appearsDisabled = isPaused
        button.title = hasFailure ? "!" : ""
        button.imagePosition = .imageLeading
        button.toolTip = isPaused ? "Gmail Notifier (Paused)" : "Gmail Notifier"
        button.setAccessibilityLabel(button.toolTip)
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        if config.accounts.isEmpty {
            let emptyItem = NSMenuItem(title: "No accounts configured", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for account in config.accounts {
                let statusText = (statuses[account.email] ?? .connecting).displayText
                let title = "\(account.email): \(statusText)"
                let item = NSMenuItem(title: title, action: #selector(openInbox(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = account.email
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        if isSigningIn {
            let signingItem = NSMenuItem(title: "Cancel Google Sign-in", action: #selector(cancelSignInAction), keyEquivalent: "")
            signingItem.target = self
            menu.addItem(signingItem)
        } else {
            let addItem = NSMenuItem(
                title: "Add Account (Sign in with Google)...",
                action: #selector(addAccountWithGoogle),
                keyEquivalent: "a"
            )
            addItem.target = self
            menu.addItem(addItem)
        }

        let removeItem = NSMenuItem(title: "Remove Account", action: nil, keyEquivalent: "")
        if config.accounts.isEmpty {
            removeItem.isEnabled = false
        } else {
            let removeSubmenu = NSMenu()
            for account in config.accounts {
                let subItem = NSMenuItem(
                    title: account.email,
                    action: #selector(removeAccountAction(_:)),
                    keyEquivalent: ""
                )
                subItem.target = self
                subItem.representedObject = account.email
                removeSubmenu.addItem(subItem)
            }
            removeItem.submenu = removeSubmenu
        }
        menu.addItem(removeItem)

        let oauthConfigItem = NSMenuItem(
            title: "Configure Google OAuth Client...",
            action: #selector(configureOAuthClientAction),
            keyEquivalent: ""
        )
        oauthConfigItem.target = self
        menu.addItem(oauthConfigItem)

        menu.addItem(.separator())

        let pauseTitle = isPaused ? "Resume Notifications" : "Pause Notifications"
        let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePause), keyEquivalent: "p")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let testItem = NSMenuItem(title: "Send Test Notification", action: #selector(sendTestNotification), keyEquivalent: "t")
        testItem.target = self
        menu.addItem(testItem)

        let notifSettingsItem = NSMenuItem(
            title: "Open Notification Settings...",
            action: #selector(openNotificationSettingsAction),
            keyEquivalent: ""
        )
        notifSettingsItem.target = self
        menu.addItem(notifSettingsItem)

        let reloadItem = NSMenuItem(title: "Reload Configuration", action: #selector(reloadMenuAction), keyEquivalent: "r")
        reloadItem.target = self
        menu.addItem(reloadItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Gmail Notifier", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func openInbox(_ sender: NSMenuItem) {
        guard let email = sender.representedObject as? String else { return }
        let url = MIMEParser.gmailWebURL(accountEmail: email, messageId: nil)
        notificationManager.openInBrowser(url)
    }

    @objc private func addAccountWithGoogle() {
        guard !isSigningIn else { return }

        let client: OAuthClientConfig
        do {
            if let existing = try CredentialStore.getOAuthClient() {
                client = existing
            } else {
                guard let configured = promptForOAuthClient(isRequiredForSignIn: true) else {
                    return
                }
                client = configured
            }
        } catch {
            showErrorAlert(title: "Keychain Error", message: error.localizedDescription)
            return
        }

        isSigningIn = true
        rebuildMenu()

        let browserOpener: @Sendable (URL) -> Void = { [weak self] url in
            Task { @MainActor in
                self?.notificationManager.openInBrowser(url)
            }
        }

        let serverSetter: @Sendable (LoopbackOAuthServer) -> Void = { [weak self] server in
            Task { @MainActor in
                self?.activeLoopbackServer = server
            }
        }

        signInTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await OAuthClient.signIn(
                    client: client,
                    openURL: browserOpener,
                    serverBox: serverSetter
                )
                await MainActor.run {
                    self.completeSignIn(email: result.email, tokens: result.tokens)
                }
            } catch OAuthError.cancelled {
                await MainActor.run {
                    self.finishSignInCleanup()
                }
            } catch {
                await MainActor.run {
                    self.finishSignInCleanup()
                    self.showErrorAlert(
                        title: "Google Sign-in Failed",
                        message: error.localizedDescription
                    )
                }
            }
        }
    }

    private func completeSignIn(email: String, tokens: OAuthTokens) {
        finishSignInCleanup()

        do {
            try CredentialStore.saveTokens(tokens, for: email)
            var updatedConfig = try ConfigStore.load()
            let newAccount = AccountConfig(email: email)

            if let existingIndex = updatedConfig.accounts.firstIndex(where: {
                $0.email.caseInsensitiveCompare(email) == .orderedSame
            }) {
                updatedConfig.accounts[existingIndex] = newAccount
            } else {
                updatedConfig.accounts.append(newAccount)
            }

            try ConfigStore.save(updatedConfig)
            reloadConfiguration()

            notificationManager.notifyInfo(
                title: "Account Added",
                subtitle: newAccount.email,
                body: "Connected \(email) via Google Sign-in.",
                url: MIMEParser.gmailWebURL(accountEmail: email, messageId: nil),
                soundEnabled: config.soundEnabled
            )
        } catch {
            showErrorAlert(
                title: "Failed to Save Account",
                message: error.localizedDescription
            )
        }
    }

    private func finishSignInCleanup() {
        isSigningIn = false
        activeLoopbackServer = nil
        signInTask = nil
        rebuildMenu()
    }

    @objc private func cancelSignInAction() {
        cancelActiveSignIn()
        finishSignInCleanup()
    }

    private func cancelActiveSignIn() {
        activeLoopbackServer?.stop()
        activeLoopbackServer = nil
        signInTask?.cancel()
        signInTask = nil
    }

    @objc private func removeAccountAction(_ sender: NSMenuItem) {
        guard let email = sender.representedObject as? String else { return }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Remove \(email)?"
        alert.informativeText = "This stops monitoring \(email) and deletes its saved credentials from macOS Keychain."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }

        do {
            try CredentialStore.deleteTokens(for: email)
            var updatedConfig = try ConfigStore.load()
            updatedConfig.accounts.removeAll { $0.email.caseInsensitiveCompare(email) == .orderedSame }
            try ConfigStore.save(updatedConfig)
            reloadConfiguration()
        } catch {
            showErrorAlert(title: "Failed to Remove Account", message: error.localizedDescription)
        }
    }

    @objc private func configureOAuthClientAction() {
        _ = promptForOAuthClient(isRequiredForSignIn: false)
    }

    private func promptForOAuthClient(isRequiredForSignIn: Bool) -> OAuthClientConfig? {
        NSApp.activate(ignoringOtherApps: true)

        let existingClient = try? CredentialStore.getOAuthClient()
        let alert = NSAlert()
        alert.messageText = isRequiredForSignIn
            ? "Configure Google OAuth Client"
            : "Google OAuth Client Settings"

        if let existingClient {
            alert.informativeText = "Current Client ID: \(existingClient.clientId)\nImport a Google Cloud Desktop OAuth JSON file (client_secret_*.json) or enter credentials manually."
        } else {
            alert.informativeText = "To show a Google Sign-in window, import a Google Cloud Desktop OAuth JSON file (client_secret_*.json) or enter a Desktop OAuth Client ID and Client Secret."
        }

        alert.addButton(withTitle: "Import JSON File...")
        alert.addButton(withTitle: "Enter Manually...")
        if existingClient != nil {
            alert.addButton(withTitle: "Clear Saved Client")
        }
        alert.addButton(withTitle: "Cancel")

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            return importOAuthClientJSONPanel()
        case .alertSecondButtonReturn:
            return enterOAuthClientManuallyAlert(existing: existingClient)
        case .alertThirdButtonReturn where existingClient != nil:
            do {
                try CredentialStore.deleteOAuthClient()
            } catch {
                showErrorAlert(title: "Keychain Error", message: error.localizedDescription)
            }
            return nil
        default:
            return nil
        }
    }

    private func importOAuthClientJSONPanel() -> OAuthClientConfig? {
        let panel = NSOpenPanel()
        panel.title = "Select Google Desktop OAuth Client JSON"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }

        do {
            let data = try Data(contentsOf: url)
            let client = try OAuthHelpers.parseGoogleClientJSON(data)
            try CredentialStore.saveOAuthClient(client)
            return client
        } catch {
            showErrorAlert(title: "Could Not Import OAuth JSON", message: error.localizedDescription)
            return nil
        }
    }

    private func enterOAuthClientManuallyAlert(existing: OAuthClientConfig?) -> OAuthClientConfig? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Enter Google Desktop OAuth Credentials"
        alert.informativeText = "From Google Cloud Console > APIs & Services > Credentials (Desktop app)."

        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 340, height: 54))
        stack.orientation = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: 340),
        ])

        let clientIdField = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 22))
        clientIdField.placeholderString = "Client ID (....apps.googleusercontent.com)"
        clientIdField.stringValue = existing?.clientId ?? ""

        let secretField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 22))
        secretField.placeholderString = "Client Secret (optional for pure PKCE, required by Google Desktop clients)"
        secretField.stringValue = existing?.clientSecret ?? ""

        stack.addArrangedSubview(clientIdField)
        stack.addArrangedSubview(secretField)
        alert.accessoryView = stack

        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else {
            return nil
        }

        let clientId = clientIdField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientId.isEmpty else {
            showErrorAlert(title: "Invalid Client ID", message: "Client ID cannot be empty.")
            return nil
        }

        let client = OAuthClientConfig(clientId: clientId, clientSecret: secretField.stringValue)
        do {
            try CredentialStore.saveOAuthClient(client)
            return client
        } catch {
            showErrorAlert(title: "Keychain Error", message: error.localizedDescription)
            return nil
        }
    }

    @objc private func togglePause() {
        isPaused.toggle()
        let paused = isPaused
        for (email, monitor) in monitors {
            statuses[email] = paused ? .paused : .connecting
            Task {
                await monitor.setPaused(paused)
            }
        }
        rebuildMenu()
        updateStatusIcon()
    }

    @objc private func sendTestNotification() {
        let email = config.accounts.first?.email ?? "example@gmail.com"

        notificationManager.sendTestNotification(
            accountEmail: email,
            soundEnabled: config.soundEnabled
        ) { [weak self] in
            self?.promptNotificationSettings()
        }
    }

    @objc private func openNotificationSettingsAction() {
        notificationManager.openNotificationSettings()
    }

    private func promptNotificationSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Enable Notifications for Gmail Notifier"
        alert.informativeText = "macOS currently blocks notifications for Gmail Notifier. Open System Settings > Notifications > Gmail Notifier and enable Allow Notifications."
        alert.addButton(withTitle: "Open Notification Settings")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            notificationManager.openNotificationSettings()
        }
    }

    private func showErrorAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    @objc private func reloadMenuAction() {
        reloadConfiguration()
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}
