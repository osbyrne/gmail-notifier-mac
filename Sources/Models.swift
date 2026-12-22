import Foundation

struct AccountConfig: Codable, Sendable, Equatable {
    var email: String

    init(email: String) {
        self.email = email
    }
}

struct AppConfig: Codable, Sendable, Equatable {
    var accounts: [AccountConfig]
    var browserBundleId: String
    var soundEnabled: Bool

    static let defaultBrowserBundleId = "com.google.Chrome"

    init(
        accounts: [AccountConfig] = [],
        browserBundleId: String = AppConfig.defaultBrowserBundleId,
        soundEnabled: Bool = true
    ) {
        self.accounts = accounts
        self.browserBundleId = browserBundleId
        self.soundEnabled = soundEnabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.accounts = try container.decodeIfPresent([AccountConfig].self, forKey: .accounts) ?? []
        self.browserBundleId = try container.decodeIfPresent(String.self, forKey: .browserBundleId)
            ?? AppConfig.defaultBrowserBundleId
        self.soundEnabled = try container.decodeIfPresent(Bool.self, forKey: .soundEnabled) ?? true
    }
}

struct AccountState: Codable, Sendable, Equatable {
    var uidValidity: UInt32
    var lastSeenUid: UInt32
    var historyId: String?
}

struct MailSummary: Sendable, Equatable {
    let accountEmail: String
    let uid: UInt32
    let from: String
    let subject: String
    let messageId: String?
}

enum ConnectionStatus: Sendable, Equatable {
    case connecting
    case connected
    case reconnecting(String)
    case authFailed(String)
    case paused

    var displayText: String {
        switch self {
        case .connecting:
            return "Connecting..."
        case .connected:
            return "Connected"
        case .reconnecting(let reason):
            return reason.isEmpty ? "Reconnecting..." : "Reconnecting (\(reason))"
        case .authFailed(let reason):
            return reason.isEmpty ? "Auth failed" : "Auth failed (\(reason))"
        case .paused:
            return "Paused"
        }
    }
}

struct OAuthClientConfig: Codable, Sendable, Equatable {
    var clientId: String
    var clientSecret: String?

    init(clientId: String, clientSecret: String? = nil) {
        self.clientId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        if let secret = clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines), !secret.isEmpty {
            self.clientSecret = secret
        } else {
            self.clientSecret = nil
        }
    }
}

struct OAuthTokens: Codable, Sendable, Equatable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var metadataOnly: Bool?

    var isExpiringSoon: Bool {
        expiresAt <= Date().addingTimeInterval(300)
    }

    func encodeData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    static func decode(from data: Data) -> OAuthTokens? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(OAuthTokens.self, from: data) {
            return decoded
        }
        return try? JSONDecoder().decode(OAuthTokens.self, from: data)
    }
}

enum AppPaths {
    static let bundleIdentifier = "com.osbyrne.gmail-notifier"

    static var supportDirectory: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent(bundleIdentifier, isDirectory: true)
    }

    static var configURL: URL {
        supportDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    static var stateURL: URL {
        supportDirectory.appendingPathComponent("state.json", isDirectory: false)
    }

    static var launchAgentsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }

    static var launchAgentURL: URL {
        launchAgentsDirectory.appendingPathComponent("\(bundleIdentifier).plist", isDirectory: false)
    }

    static var logsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
    }

    static func ensureSupportDirectory() throws {
        try FileManager.default.createDirectory(
            at: supportDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
}

enum ConfigStore {
    static func load(from url: URL = AppPaths.configURL) throws -> AppConfig {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return AppConfig()
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(AppConfig.self, from: data)
    }

    static func save(_ config: AppConfig, to url: URL = AppPaths.configURL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

actor StateStore {
    private let fileURL: URL
    private var states: [String: AccountState]

    init(fileURL: URL = AppPaths.stateURL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: AccountState].self, from: data) {
            self.states = decoded
        } else {
            self.states = [:]
        }
    }

    func state(for email: String) -> AccountState? {
        states[email.lowercased()]
    }

    func update(email: String, uidValidity: UInt32, lastSeenUid: UInt32) throws {
        states[email.lowercased()] = AccountState(uidValidity: uidValidity, lastSeenUid: lastSeenUid)
        try persist()
    }

    func updateHistory(email: String, id: String) throws {
        states[email.lowercased()] = AccountState(uidValidity: 0, lastSeenUid: 0, historyId: id)
        try persist()
    }

    private func persist() throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(states)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
