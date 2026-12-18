import Foundation
import Security

enum CredentialStoreError: Error, LocalizedError {
    case encodingError
    case unexpectedStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .encodingError:
            return "Failed to encode or decode Keychain credentials."
        case .unexpectedStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))."
        }
    }
}

struct StoredCredentials: Codable, Equatable, Sendable {
    var oauthClient: OAuthClientConfig?
    var tokens: [String: OAuthTokens]

    init(oauthClient: OAuthClientConfig? = nil, tokens: [String: OAuthTokens] = [:]) {
        self.oauthClient = oauthClient
        self.tokens = tokens
    }
}

protocol CredentialBackend: Sendable {
    func loadData() throws -> Data?
    func saveData(_ data: Data) throws
    func deleteData() throws
}

struct KeychainBackend: CredentialBackend {
    let service: String
    let account: String
    let label: String

    init(
        service: String = AppPaths.bundleIdentifier,
        account: String = "credentials",
        label: String = "Gmail Notifier Credentials"
    ) {
        self.service = service
        self.account = account
        self.label = label
    }

    func loadData() throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw CredentialStoreError.unexpectedStatus(status)
        }
        guard let data = item as? Data else {
            throw CredentialStoreError.encodingError
        }
        return data
    }

    func saveData(_ data: Data) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw CredentialStoreError.unexpectedStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrLabel as String] = label
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw CredentialStoreError.unexpectedStatus(addStatus)
        }
    }

    func deleteData() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]

        let status = SecItemDelete(query as CFDictionary)
        if status == errSecItemNotFound || status == errSecSuccess {
            return
        }
        throw CredentialStoreError.unexpectedStatus(status)
    }
}

/// Thread-safe macOS Keychain credential store backed by a single Keychain item
/// with an in-memory cache. Using one item + caching ensures that after a rebuild,
/// approving Keychain access ("Always Allow") once covers the OAuth client and all accounts.
final class CredentialStore: @unchecked Sendable {
    static let shared = CredentialStore()

    private let backend: any CredentialBackend
    private let lock = NSLock()
    private var cached: StoredCredentials?

    init(backend: any CredentialBackend = KeychainBackend()) {
        self.backend = backend
    }

    func saveTokens(_ tokens: OAuthTokens, for email: String) throws {
        try withLock {
            var creds = try loadUnlocked()
            creds.tokens[email.lowercased()] = tokens
            try saveUnlocked(creds)
        }
    }

    func getTokens(for email: String) throws -> OAuthTokens? {
        try withLock {
            let creds = try loadUnlocked()
            return creds.tokens[email.lowercased()]
        }
    }

    func deleteTokens(for email: String) throws {
        try withLock {
            var creds = try loadUnlocked()
            creds.tokens.removeValue(forKey: email.lowercased())
            try saveUnlocked(creds)
        }
    }

    func saveOAuthClient(_ client: OAuthClientConfig) throws {
        try withLock {
            var creds = try loadUnlocked()
            creds.oauthClient = client
            try saveUnlocked(creds)
        }
    }

    func getOAuthClient() throws -> OAuthClientConfig? {
        try withLock {
            let creds = try loadUnlocked()
            return creds.oauthClient
        }
    }

    func deleteOAuthClient() throws {
        try withLock {
            var creds = try loadUnlocked()
            creds.oauthClient = nil
            try saveUnlocked(creds)
        }
    }

    static func saveTokens(_ tokens: OAuthTokens, for email: String) throws {
        try shared.saveTokens(tokens, for: email)
    }

    static func getTokens(for email: String) throws -> OAuthTokens? {
        try shared.getTokens(for: email)
    }

    static func deleteTokens(for email: String) throws {
        try shared.deleteTokens(for: email)
    }

    static func saveOAuthClient(_ client: OAuthClientConfig) throws {
        try shared.saveOAuthClient(client)
    }

    static func getOAuthClient() throws -> OAuthClientConfig? {
        try shared.getOAuthClient()
    }

    static func deleteOAuthClient() throws {
        try shared.deleteOAuthClient()
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func loadUnlocked() throws -> StoredCredentials {
        if let cached {
            return cached
        }
        guard let data = try backend.loadData() else {
            let empty = StoredCredentials()
            cached = empty
            return empty
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(StoredCredentials.self, from: data) {
            cached = decoded
            return decoded
        }
        if let decoded = try? JSONDecoder().decode(StoredCredentials.self, from: data) {
            cached = decoded
            return decoded
        }
        throw CredentialStoreError.encodingError
    }

    private func saveUnlocked(_ creds: StoredCredentials) throws {
        if creds.oauthClient == nil && creds.tokens.isEmpty {
            try backend.deleteData()
            cached = creds
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(creds)
        try backend.saveData(data)
        cached = creds
    }
}
