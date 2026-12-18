import Darwin
import Foundation

enum CLI {
    static func run(arguments: [String]) async -> Int32 {
        guard let command = arguments.first else {
            printUsage()
            return 0
        }

        switch command {
        case "-h", "--help", "help":
            printUsage()
            return 0
        case "list":
            return listAccounts()
        case "install-agent":
            return installAgent()
        case "uninstall-agent":
            return uninstallAgent()
        default:
            fputs("Unknown command: \(command)\n\n", stderr)
            printUsage()
            return 1
        }
    }

    private static func printUsage() {
        let text = """
        Gmail Notifier (macOS IMAP IDLE background notifier)

        Usage:
          gmail-notifier                     Launch menu bar app
          gmail-notifier --daemon            Launch menu bar app
          gmail-notifier list                Show config and OAuth Keychain status
          gmail-notifier install-agent       Install and load LaunchAgent in ~/Library/LaunchAgents
          gmail-notifier uninstall-agent     Unload and remove LaunchAgent
          gmail-notifier --help              Show this help message
        """
        print(text)
    }

    private static func listAccounts() -> Int32 {
        do {
            let config = try ConfigStore.load()
            let oauthClient = try? CredentialStore.getOAuthClient()
            print("Config file: \(AppPaths.configURL.path)")
            print("Browser bundle ID: \(config.browserBundleId)")
            print("Sound enabled: \(config.soundEnabled)")
            print("OAuth client: \(oauthClient != nil ? "configured" : "not configured")")
            if config.accounts.isEmpty {
                print("Accounts: none configured")
                return 0
            }
            print("Accounts:")
            for account in config.accounts {
                let hasTokens = (try? CredentialStore.getTokens(for: account.email)) != nil
                let tokenState = hasTokens ? "Keychain: OAuth" : "Keychain: missing"
                print("  - \(account.email) (\(tokenState))")
            }
            return 0
        } catch {
            fputs("Failed to read configuration: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func installAgent() -> Int32 {
        let executablePath = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let fm = FileManager.default
        let agentURL = AppPaths.launchAgentURL
        let outLog = AppPaths.logsDirectory.appendingPathComponent("gmail-notifier.out.log").path
        let errLog = AppPaths.logsDirectory.appendingPathComponent("gmail-notifier.err.log").path

        let plist: [String: Any] = [
            "Label": AppPaths.bundleIdentifier,
            "ProgramArguments": [executablePath, "--daemon"],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": outLog,
            "StandardErrorPath": errLog,
        ]

        do {
            try fm.createDirectory(at: AppPaths.launchAgentsDirectory, withIntermediateDirectories: true)
            try fm.createDirectory(at: AppPaths.logsDirectory, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: agentURL, options: .atomic)
            print("Wrote LaunchAgent plist to \(agentURL.path)")

            let uid = getuid()
            let domain = "gui/\(uid)"
            _ = runLaunchctl(["bootout", domain, agentURL.path])
            let rc = runLaunchctl(["bootstrap", domain, agentURL.path])
            if rc == 0 {
                print("LaunchAgent loaded into \(domain).")
            } else {
                print("LaunchAgent written. Run manually if needed: launchctl bootstrap \(domain) \(agentURL.path)")
            }
            return 0
        } catch {
            fputs("Failed to install LaunchAgent: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func uninstallAgent() -> Int32 {
        let agentURL = AppPaths.launchAgentURL
        let uid = getuid()
        let domain = "gui/\(uid)"
        _ = runLaunchctl(["bootout", domain, agentURL.path])

        do {
            if FileManager.default.fileExists(atPath: agentURL.path) {
                try FileManager.default.removeItem(at: agentURL)
                print("Removed LaunchAgent plist at \(agentURL.path)")
            } else {
                print("LaunchAgent plist not found at \(agentURL.path)")
            }
            return 0
        } catch {
            fputs("Failed to remove LaunchAgent: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func runLaunchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return 1
        }
    }
}
