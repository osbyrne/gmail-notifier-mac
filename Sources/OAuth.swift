import CommonCrypto
import Foundation
import Network
import Security

enum OAuthError: Error, LocalizedError {
    case invalidClientJSON(String)
    case missingOAuthClient
    case missingCredentials(String)
    case listenerFailed(String)
    case authorizationFailed(String)
    case stateMismatch
    case timeout
    case cancelled
    case authorizationRevoked(String)
    case transientError(String)
    case tokenExchangeFailed(String)
    case userInfoFailed(String)

    var isFatalAuthFailure: Bool {
        switch self {
        case .missingOAuthClient, .missingCredentials, .authorizationRevoked, .authorizationFailed:
            return true
        case .invalidClientJSON, .listenerFailed, .stateMismatch, .timeout, .cancelled,
             .transientError, .tokenExchangeFailed, .userInfoFailed:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidClientJSON(let msg):
            return "Invalid Google OAuth client JSON: \(msg)"
        case .missingOAuthClient:
            return "Google OAuth client is not configured yet."
        case .missingCredentials(let email):
            return "No OAuth tokens stored for \(email)."
        case .listenerFailed(let msg):
            return "Local OAuth callback listener failed: \(msg)"
        case .authorizationFailed(let msg):
            return "Google sign-in failed: \(msg)"
        case .stateMismatch:
            return "OAuth state mismatch; please try signing in again."
        case .timeout:
            return "Google sign-in timed out."
        case .cancelled:
            return "Google sign-in was cancelled."
        case .authorizationRevoked(let msg):
            return "Google authorization expired or was revoked: \(msg)"
        case .transientError(let msg):
            return "Temporary Google OAuth error: \(msg)"
        case .tokenExchangeFailed(let msg):
            return "Google token exchange failed: \(msg)"
        case .userInfoFailed(let msg):
            return "Failed to fetch Google account email: \(msg)"
        }
    }
}

enum OAuthCallbackResult: Sendable, Equatable {
    case success(code: String, state: String)
    case failure(String)
    case ignore
    case invalid
}

enum OAuthHelpers {
    static let authEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
    static let tokenEndpoint = "https://oauth2.googleapis.com/token"
    static let userInfoEndpoint = "https://www.googleapis.com/oauth2/v2/userinfo"
    static let scope = "https://www.googleapis.com/auth/gmail.metadata https://www.googleapis.com/auth/userinfo.email"

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func sha256(_ input: String) -> Data {
        let data = Data(input.utf8)
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_SHA256(buffer.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash)
    }

    static func pkceChallenge(for verifier: String) -> String {
        base64URLEncode(sha256(verifier))
    }

    static func generateRandomURLSafeToken(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status == errSecSuccess {
            return base64URLEncode(Data(bytes))
        }
        return base64URLEncode(Data((UUID().uuidString + UUID().uuidString).utf8))
    }

    static func parseGoogleClientJSON(_ data: Data) throws -> OAuthClientConfig {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OAuthError.invalidClientJSON("Expected a JSON object.")
        }

        let payload: [String: Any]
        if let installed = root["installed"] as? [String: Any] {
            payload = installed
        } else if let web = root["web"] as? [String: Any] {
            payload = web
        } else {
            payload = root
        }

        guard let clientId = payload["client_id"] as? String,
              !clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OAuthError.invalidClientJSON("Missing client_id.")
        }
        let clientSecret = payload["client_secret"] as? String
        return OAuthClientConfig(clientId: clientId, clientSecret: clientSecret)
    }

    static func buildAuthorizationURL(
        clientId: String,
        redirectURI: String,
        state: String,
        codeChallenge: String
    ) -> URL {
        var components = URLComponents(string: authEndpoint)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent select_account"),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        return components.url!
    }

    static func parseLoopbackCallbackRequest(_ rawHTTP: String) -> OAuthCallbackResult {
        guard let firstLine = rawHTTP.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).first else {
            return .invalid
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            return .invalid
        }
        let target = String(parts[1])
        if target == "/favicon.ico" {
            return .ignore
        }

        guard let components = URLComponents(string: "http://127.0.0.1\(target)") else {
            return .invalid
        }
        let items = components.queryItems ?? []
        let queryMap = Dictionary(items.compactMap { item in
            item.value.map { (item.name, $0) }
        }, uniquingKeysWith: { first, _ in first })

        if let error = queryMap["error"] {
            let desc = queryMap["error_description"] ?? error
            return .failure(desc)
        }
        if let code = queryMap["code"], let state = queryMap["state"], !code.isEmpty, !state.isEmpty {
            return .success(code: code, state: state)
        }
        return .invalid
    }

    static func formURLEncodedBody(_ parameters: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = parameters.map { key, value in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(encodedKey)=\(encodedValue)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }
}

final class LoopbackOAuthServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.osbyrne.gmail-notifier.oauth-loopback")
    private var listener: NWListener?
    private var readyWaiter: CheckedContinuation<UInt16, Error>?
    private var callbackWaiter: CheckedContinuation<String, Error>?
    private var expectedState: String?
    private var timeoutTimer: DispatchSourceTimer?
    private var isStopped = false

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            queue.async { [self] in
                if self.isStopped {
                    continuation.resume(throwing: OAuthError.cancelled)
                    return
                }

                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

                do {
                    let nwListener = try NWListener(using: parameters)
                    self.listener = nwListener
                    self.readyWaiter = continuation

                    nwListener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            if let port = nwListener.port?.rawValue, let waiter = self.readyWaiter {
                                self.readyWaiter = nil
                                waiter.resume(returning: port)
                            }
                        case .failed(let error):
                            self.failOnQueue(OAuthError.listenerFailed(error.localizedDescription))
                        case .cancelled:
                            self.failOnQueue(OAuthError.cancelled)
                        default:
                            break
                        }
                    }

                    nwListener.newConnectionHandler = { [weak self] connection in
                        self?.handleConnectionOnQueue(connection)
                    }

                    nwListener.start(queue: self.queue)
                } catch {
                    continuation.resume(throwing: OAuthError.listenerFailed(error.localizedDescription))
                }
            }
        }
    }

    func waitForCallback(expectedState: String, timeoutSeconds: TimeInterval = 300) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            queue.async { [self] in
                if self.isStopped {
                    continuation.resume(throwing: OAuthError.cancelled)
                    return
                }
                self.expectedState = expectedState
                self.callbackWaiter = continuation

                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler { [weak self] in
                    self?.failOnQueue(OAuthError.timeout)
                }
                self.timeoutTimer = timer
                timer.resume()
            }
        }
    }

    func stop() {
        queue.async { [self] in
            self.failOnQueue(OAuthError.cancelled)
        }
    }

    private func handleConnectionOnQueue(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            let rawHTTP = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let result = OAuthHelpers.parseLoopbackCallbackRequest(rawHTTP)

            switch result {
            case .ignore:
                self.sendHTTPResponse(
                    connection: connection,
                    status: "404 Not Found",
                    body: "<html><body>Not found</body></html>"
                )
            case .invalid:
                self.sendHTTPResponse(
                    connection: connection,
                    status: "400 Bad Request",
                    body: self.htmlPage(
                        title: "Invalid OAuth Callback",
                        message: "Missing authorization parameters. Please try signing in again."
                    )
                )
            case .failure(let message):
                self.sendHTTPResponse(
                    connection: connection,
                    status: "200 OK",
                    body: self.htmlPage(
                        title: "Sign-in Cancelled",
                        message: "Google did not grant access (\(self.escapeHTML(message))). You can close this tab."
                    )
                )
                self.failOnQueue(OAuthError.authorizationFailed(message))
            case .success(let code, let state):
                guard state == self.expectedState else {
                    self.sendHTTPResponse(
                        connection: connection,
                        status: "400 Bad Request",
                        body: self.htmlPage(
                            title: "State Mismatch",
                            message: "OAuth state verification failed. Please retry from the menu bar."
                        )
                    )
                    self.failOnQueue(OAuthError.stateMismatch)
                    return
                }
                self.sendHTTPResponse(
                    connection: connection,
                    status: "200 OK",
                    body: self.htmlPage(
                        title: "Signed in to Gmail Notifier",
                        message: "Authorization complete. You can close this browser tab and return to Gmail Notifier."
                    )
                )
                self.succeedOnQueue(code)
            }
        }
    }

    private func sendHTTPResponse(connection: NWConnection, status: String, body: String) {
        let bodyData = Data(body.utf8)
        let header = [
            "HTTP/1.1 \(status)",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(bodyData.count)",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")
        var responseData = Data(header.utf8)
        responseData.append(bodyData)

        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func htmlPage(title: String, message: String) -> String {
        """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"><title>\(escapeHTML(title))</title></head>
        <body style="font-family: -apple-system, BlinkMacSystemFont, sans-serif; max-width: 520px; margin: 72px auto; padding: 0 24px; color: #1f2328;">
          <h2 style="margin-bottom: 12px;">\(escapeHTML(title))</h2>
          <p style="line-height: 1.5; color: #444;">\(escapeHTML(message))</p>
        </body>
        </html>
        """
    }

    private func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func succeedOnQueue(_ code: String) {
        timeoutTimer?.cancel()
        timeoutTimer = nil
        if let waiter = callbackWaiter {
            callbackWaiter = nil
            waiter.resume(returning: code)
        }
        cleanupListenerOnQueue()
    }

    private func failOnQueue(_ error: Error) {
        isStopped = true
        timeoutTimer?.cancel()
        timeoutTimer = nil
        if let waiter = readyWaiter {
            readyWaiter = nil
            waiter.resume(throwing: error)
        }
        if let waiter = callbackWaiter {
            callbackWaiter = nil
            waiter.resume(throwing: error)
        }
        cleanupListenerOnQueue()
    }

    private func cleanupListenerOnQueue() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
    }
}

enum OAuthClient {
    private struct TokenResponse: Decodable {
        let scope: String?
        let access_token: String?
        let expires_in: Int?
        let refresh_token: String?
        let error: String?
        let error_description: String?
    }

    private struct UserInfoResponse: Decodable {
        let email: String?
    }

    static func signIn(
        client: OAuthClientConfig,
        openURL: @escaping @Sendable (URL) -> Void,
        serverBox: (@Sendable (LoopbackOAuthServer) -> Void)? = nil
    ) async throws -> (email: String, tokens: OAuthTokens) {
        let server = LoopbackOAuthServer()
        serverBox?(server)
        defer { server.stop() }

        let port = try await server.start()
        let redirectURI = "http://127.0.0.1:\(port)/oauth/callback"
        let verifier = OAuthHelpers.generateRandomURLSafeToken(byteCount: 32)
        let challenge = OAuthHelpers.pkceChallenge(for: verifier)
        let state = OAuthHelpers.generateRandomURLSafeToken(byteCount: 24)

        let authURL = OAuthHelpers.buildAuthorizationURL(
            clientId: client.clientId,
            redirectURI: redirectURI,
            state: state,
            codeChallenge: challenge
        )
        openURL(authURL)

        let code = try await server.waitForCallback(expectedState: state)
        let tokens = try await exchangeCode(
            code: code,
            codeVerifier: verifier,
            redirectURI: redirectURI,
            client: client
        )
        let email = try await fetchUserEmail(accessToken: tokens.accessToken)
        return (email, tokens)
    }

    static func validAccessToken(for email: String, forceRefresh: Bool = false) async throws -> String {
        guard let tokens = try CredentialStore.getTokens(for: email) else {
            throw OAuthError.missingCredentials(email)
        }
        if !forceRefresh && !tokens.isExpiringSoon {
            return tokens.accessToken
        }
        guard let client = try CredentialStore.getOAuthClient() else {
            throw OAuthError.missingOAuthClient
        }
        let refreshed = try await refreshTokens(current: tokens, client: client)
        try CredentialStore.saveTokens(refreshed, for: email)
        return refreshed.accessToken
    }

    static func refreshTokens(current: OAuthTokens, client: OAuthClientConfig) async throws -> OAuthTokens {
        var params: [(String, String)] = [
            ("client_id", client.clientId),
            ("refresh_token", current.refreshToken),
            ("grant_type", "refresh_token"),
        ]
        if let secret = client.clientSecret {
            params.append(("client_secret", secret))
        }

        let response = try await postTokenRequest(params)
        guard let accessToken = response.access_token, !accessToken.isEmpty else {
            let reason = response.error_description ?? response.error ?? "Missing access_token"
            throw OAuthError.tokenExchangeFailed(reason)
        }
        let expiresIn = TimeInterval(response.expires_in ?? 3600)
        return OAuthTokens(
            accessToken: accessToken,
            refreshToken: response.refresh_token ?? current.refreshToken,
            expiresAt: Date().addingTimeInterval(expiresIn),
            metadataOnly: current.metadataOnly
        )
    }

    private static func exchangeCode(
        code: String,
        codeVerifier: String,
        redirectURI: String,
        client: OAuthClientConfig
    ) async throws -> OAuthTokens {
        var params: [(String, String)] = [
            ("code", code),
            ("client_id", client.clientId),
            ("redirect_uri", redirectURI),
            ("grant_type", "authorization_code"),
            ("code_verifier", codeVerifier),
        ]
        if let secret = client.clientSecret {
            params.append(("client_secret", secret))
        }

        let response = try await postTokenRequest(params)
        guard let accessToken = response.access_token, !accessToken.isEmpty else {
            let reason = response.error_description ?? response.error ?? "Missing access_token"
            throw OAuthError.tokenExchangeFailed(reason)
        }
        if let granted = response.scope, !granted.split(separator: " ").contains("https://www.googleapis.com/auth/gmail.metadata") {
            throw OAuthError.authorizationFailed("Google did not grant access to Gmail metadata.")
        }
        guard let refreshToken = response.refresh_token, !refreshToken.isEmpty else {
            throw OAuthError.tokenExchangeFailed("Google did not return a refresh_token. Try revoking prior app access or re-consenting.")
        }
        let expiresIn = TimeInterval(response.expires_in ?? 3600)
        return OAuthTokens(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Date().addingTimeInterval(expiresIn),
            metadataOnly: true
        )
    }

    static func classifyTokenHTTPError(statusCode: Int, errorCode: String?, errorDescription: String?) -> OAuthError {
        let reason = errorDescription ?? errorCode ?? "HTTP \(statusCode)"
        let normalizedCode = errorCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalizedCode {
        case "invalid_grant", "invalid_client", "unauthorized_client", "invalid_scope":
            return .authorizationRevoked(reason)
        default:
            break
        }
        if statusCode >= 500 || statusCode == 429 || statusCode == 408 {
            return .transientError(reason)
        }
        return .tokenExchangeFailed(reason)
    }

    private static func postTokenRequest(_ params: [(String, String)]) async throws -> TokenResponse {
        var request = URLRequest(url: URL(string: OAuthHelpers.tokenEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = OAuthHelpers.formURLEncodedBody(params)

        let (data, response) = try await URLSession.shared.data(for: request)
        let decoded = try? JSONDecoder().decode(TokenResponse.self, from: data)
        if let httpResponse = response as? HTTPURLResponse, !(200...299).contains(httpResponse.statusCode) {
            throw classifyTokenHTTPError(
                statusCode: httpResponse.statusCode,
                errorCode: decoded?.error,
                errorDescription: decoded?.error_description
            )
        }
        guard let decoded else {
            throw OAuthError.tokenExchangeFailed("Unreadable token response from Google.")
        }
        return decoded
    }

    private static func fetchUserEmail(accessToken: String) async throws -> String {
        var request = URLRequest(url: URL(string: OAuthHelpers.userInfoEndpoint)!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let httpResponse = response as? HTTPURLResponse, !(200...299).contains(httpResponse.statusCode) {
            throw OAuthError.userInfoFailed("HTTP \(httpResponse.statusCode)")
        }
        let decoded = try JSONDecoder().decode(UserInfoResponse.self, from: data)
        guard let email = decoded.email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty else {
            throw OAuthError.userInfoFailed("Email missing in Google userinfo response.")
        }
        return email
    }
}
