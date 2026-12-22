import Foundation

private var failures: [String] = []

private func expectEqual<T: Equatable>(
    _ actual: T,
    _ expected: T,
    _ label: String,
    file: StaticString = #file,
    line: UInt = #line
) {
    if actual != expected {
        failures.append("\(file):\(line) [\(label)] expected \(String(reflecting: expected)), got \(String(reflecting: actual))")
    }
}

private func expectTrue(
    _ condition: Bool,
    _ label: String,
    file: StaticString = #file,
    line: UInt = #line
) {
    if !condition {
        failures.append("\(file):\(line) [\(label)] condition was false")
    }
}

@main
struct TestRunner {
    static func main() {
        testRFC2047Decoding()
        testHeaderUnfoldingAndParsing()
        testFriendlySender()
        testGmailWebURL()
        testIMAPStreamDecoderAndFetchParsing()
        testSelectAndSearchParsing()
        testOAuthHelpers()
        testXOAuth2Payload()
        testGmailMetadata()
        testOAuthTokensCoding()
        testOAuthErrorClassification()
        testCredentialStore()

        if failures.isEmpty {
            print("All unit tests passed.")
        } else {
            for failure in failures {
                fputs("FAIL: \(failure)\n", stderr)
            }
            exit(1)
        }
    }

    private static func testRFC2047Decoding() {
        expectEqual(
            MIMEParser.decodeRFC2047("Hello plain ASCII"),
            "Hello plain ASCII",
            "plain ASCII passthrough"
        )

        expectEqual(
            MIMEParser.decodeRFC2047("=?UTF-8?Q?R=C3=A9union_d'=C3=A9quipe?="),
            "Réunion d'équipe",
            "UTF-8 Q-encoding with French accents"
        )

        let base64Input = "=?UTF-8?B?Tm91dmVsbGUgZmFjdHVyZSA6IEFjbWU=?="
        expectEqual(
            MIMEParser.decodeRFC2047(base64Input),
            "Nouvelle facture : Acme",
            "UTF-8 B-encoding"
        )

        let isoInput = "=?ISO-8859-1?Q?Caf=E9_cr=E8me?="
        expectEqual(
            MIMEParser.decodeRFC2047(isoInput),
            "Café crème",
            "ISO-8859-1 Q-encoding"
        )

        let adjacentWords = "=?UTF-8?Q?Bonjour_?= =?UTF-8?Q?Oscar?="
        expectEqual(
            MIMEParser.decodeRFC2047(adjacentWords),
            "Bonjour Oscar",
            "adjacent encoded words collapse separating whitespace"
        )

        let latin9Input = "=?ISO-8859-15?Q?Facture_10=A4_Caf=E9?="
        expectEqual(
            MIMEParser.decodeRFC2047(latin9Input),
            "Facture 10€ Café",
            "ISO-8859-15 Q-encoding preserves Euro sign and accents"
        )
    }

    private static func testHeaderUnfoldingAndParsing() {
        let raw = [
            "From: \"Alice Martin\" <alice@example.com>",
            "Subject: =?UTF-8?Q?Re:_Project_?=",
            " =?UTF-8?Q?Update?=",
            "Message-ID: <abc+123@mail.example.com>",
            "",
        ].joined(separator: "\r\n")

        let headers = MIMEParser.parseHeaders(raw)
        expectEqual(headers["from"], "\"Alice Martin\" <alice@example.com>", "parsed From")
        expectEqual(MIMEParser.decodeRFC2047(headers["subject"] ?? ""), "Re: Project Update", "unfolded Subject")
        expectEqual(headers["message-id"], "<abc+123@mail.example.com>", "parsed Message-ID")
    }

    private static func testFriendlySender() {
        expectEqual(
            MIMEParser.friendlySender(from: "\"Alice Martin\" <alice@example.com>"),
            "Alice Martin",
            "quoted display name"
        )
        expectEqual(
            MIMEParser.friendlySender(from: "=?UTF-8?Q?Jean-Luc_Picard?= <jl@starfleet.org>"),
            "Jean-Luc Picard",
            "RFC 2047 display name"
        )
        expectEqual(
            MIMEParser.friendlySender(from: "<noreply@github.com>"),
            "noreply@github.com",
            "angle-bracket bare address"
        )
        expectEqual(
            MIMEParser.friendlySender(from: "alerts@company.example"),
            "alerts@company.example",
            "plain address"
        )
        expectEqual(
            MIMEParser.friendlySender(from: "\"O\\\"Connor, Bob\" <bob@example.com>"),
            "O\"Connor, Bob",
            "unescapes quotes in display name"
        )
    }

    private static func testGmailWebURL() {
        let urlWithId = MIMEParser.gmailWebURL(
            accountEmail: "work@company.example",
            messageId: "<CA+xyz123=456@mail.gmail.com>"
        )
        expectEqual(
            urlWithId.absoluteString,
            "https://mail.google.com/mail/?authuser=work@company.example#search/rfc822msgid:CA%2Bxyz123%3D456%40mail.gmail.com",
            "URL with percent-encoded Message-ID"
        )

        let fallbackUrl = MIMEParser.gmailWebURL(accountEmail: "user@gmail.com", messageId: nil)
        expectEqual(
            fallbackUrl.absoluteString,
            "https://mail.google.com/mail/?authuser=user@gmail.com#inbox",
            "URL fallback to inbox"
        )
    }

    private static func testIMAPStreamDecoderAndFetchParsing() {
        let headerBlock = "From: Bob <bob@example.com>\r\nSubject: Status\r\nMessage-ID: <msg-42@example.com>\r\n\r\n"
        let headerBytes = headerBlock.utf8.count
        let wire = "* 12 FETCH (UID 456 FLAGS () BODY[HEADER.FIELDS (FROM SUBJECT MESSAGE-ID)] {\(headerBytes)}\r\n\(headerBlock))\r\nA0004 OK Success\r\n"
        let wireData = Data(wire.utf8)

        var decoder = IMAPStreamDecoder()
        var collected: [IMAPRecord] = []

        // Feed in small chunks to verify literal framing across TCP packet boundaries.
        let chunkSize = 11
        var offset = 0
        while offset < wireData.count {
            let end = min(offset + chunkSize, wireData.count)
            let chunk = wireData.subdata(in: offset..<end)
            collected.append(contentsOf: decoder.append(chunk))
            offset = end
        }

        expectEqual(collected.count, 2, "two records decoded from chunked stream")
        let messages = IMAPParser.parseFetchResponse(collected)
        expectEqual(messages.count, 1, "one FETCH message parsed")
        if let first = messages.first {
            expectEqual(first.uid, 456, "parsed UID")
            expectEqual(first.flags, [], "parsed empty FLAGS")
            expectEqual(first.rawHeaders, headerBlock, "exact header literal preserved")
        }
    }

    private static func testSelectAndSearchParsing() {
        let selectLines = [
            "* FLAGS (\\Answered \\Flagged \\Draft \\Deleted \\Seen)",
            "* OK [UIDVALIDITY 642198] UIDs valid.",
            "* OK [UIDNEXT 1042] Predicted next UID.",
            "A0002 OK [READ-WRITE] INBOX selected.",
        ]
        let meta = IMAPParser.parseSelectMetadata(selectLines)
        expectEqual(meta.uidValidity, 642198, "UIDVALIDITY parsed")
        expectEqual(meta.uidNext, 1042, "UIDNEXT parsed")

        let searchLines = [
            "* SEARCH 1040 1041",
            "A0003 OK SEARCH completed",
        ]
        expectEqual(IMAPParser.parseSearchUIDs(searchLines), [1040, 1041], "SEARCH UIDs parsed")
        expectEqual(IMAPParser.parseExistsCount(in: "* 15 EXISTS"), 15, "EXISTS count parsed")
        expectTrue(IMAPParser.parseExistsCount(in: "* 1 FETCH (FLAGS (\\Seen))") == nil, "non-EXISTS ignored")
    }

    private static func testOAuthHelpers() {
        // RFC 7636 Appendix B test vector
        expectEqual(
            OAuthHelpers.pkceChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
            "PKCE S256 challenge matches RFC 7636 vector"
        )

        let installedJSON = Data(#"{"installed":{"client_id":"cid-123.apps.googleusercontent.com","client_secret":"sec-456"}}"#.utf8)
        let webJSON = Data(#"{"web":{"client_id":"cid-web","client_secret":"sec-web"}}"#.utf8)
        let flatJSON = Data(#"{"client_id":"cid-flat"}"#.utf8)

        expectEqual(
            try? OAuthHelpers.parseGoogleClientJSON(installedJSON),
            OAuthClientConfig(clientId: "cid-123.apps.googleusercontent.com", clientSecret: "sec-456"),
            "parses installed OAuth JSON"
        )
        expectEqual(
            try? OAuthHelpers.parseGoogleClientJSON(webJSON),
            OAuthClientConfig(clientId: "cid-web", clientSecret: "sec-web"),
            "parses web OAuth JSON"
        )
        expectEqual(
            try? OAuthHelpers.parseGoogleClientJSON(flatJSON),
            OAuthClientConfig(clientId: "cid-flat", clientSecret: nil),
            "parses flat OAuth JSON without secret"
        )

        expectEqual(
            OAuthHelpers.parseLoopbackCallbackRequest("GET /oauth/callback?code=abc123&state=xyz HTTP/1.1\r\nHost: 127.0.0.1\r\n"),
            .success(code: "abc123", state: "xyz"),
            "parses valid loopback OAuth callback"
        )
        expectEqual(
            OAuthHelpers.parseLoopbackCallbackRequest("GET /oauth/callback?error=access_denied HTTP/1.1\r\n"),
            .failure("access_denied"),
            "parses error loopback OAuth callback"
        )
        expectEqual(
            OAuthHelpers.parseLoopbackCallbackRequest("GET /favicon.ico HTTP/1.1\r\n"),
            .ignore,
            "ignores favicon request"
        )

        let authURL = OAuthHelpers.buildAuthorizationURL(
            clientId: "cid-123",
            redirectURI: "http://127.0.0.1:54321/oauth/callback",
            state: "st-1",
            codeChallenge: "ch-1"
        )
        let components = URLComponents(url: authURL, resolvingAgainstBaseURL: false)
        let query = Dictionary((components?.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { a, _ in a })
        expectEqual(query["scope"], "https://www.googleapis.com/auth/gmail.metadata https://www.googleapis.com/auth/userinfo.email", "OAuth scope")
        expectEqual(query["access_type"], "offline", "OAuth offline access")
        expectEqual(query["code_challenge_method"], "S256", "OAuth PKCE S256")
        expectEqual(query["prompt"], "consent select_account", "OAuth prompt")
    }

    private static func testXOAuth2Payload() {
        let payload = IMAPParser.xoauth2Payload(email: "user@gmail.com", accessToken: "ya29.token")
        let decoded = Data(base64Encoded: payload).flatMap { String(data: $0, encoding: .utf8) }
        expectEqual(
            decoded,
            "user=user@gmail.com\u{01}auth=Bearer ya29.token\u{01}\u{01}",
            "XOAUTH2 SASL payload matches RFC format"
        )
    }

    private static func testGmailMetadata() {
        let history = #"{"historyId":"123","history":[{},{"messagesAdded":[{"message":{"id":"a1"}}]}],"nextPageToken":"more"}"#
        let page = try? JSONDecoder().decode(GmailMetadata.History.self, from: Data(history.utf8))
        expectEqual(page?.ids, ["a1"], "extracts added message IDs")
        expectEqual(page?.nextPageToken, "more", "preserves pagination")
        let json = #"{"labelIds":["INBOX","UNREAD"],"payload":{"headers":[{"name":"From","value":"Alex <a@example.org>"},{"name":"subject","value":"Hello"},{"name":"Message-ID","value":"<id@example.org>"}]}}"#
        func summary(_ input: String) -> MailSummary? {
            let message = try? JSONDecoder().decode(GmailMetadata.Message.self, from: Data(input.utf8))
            return message?.summary(email: "me@example.org", id: "a1")
        }
        expectEqual(summary(json)?.messageId, "id@example.org", "normalizes message ID")
        expectEqual(summary(json)?.subject, "Hello", "case insensitive subject")
        expectEqual(summary(json)?.from, "Alex", "sender display name")
        for label in ["INBOX", "UNREAD"] {
            expectEqual(summary(json.replacingOccurrences(of: label, with: "OTHER")), nil, "requires " + label)
        }
    }

    private static func testOAuthTokensCoding() {
        let tokens = OAuthTokens(
            accessToken: "acc-1",
            refreshToken: "ref-1",
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let encoded = try? tokens.encodeData()
        expectEqual(encoded.flatMap(OAuthTokens.decode(from:)), tokens, "round-trips OAuth tokens")
    }

    private static func testOAuthErrorClassification() {
        let revoked = OAuthClient.classifyTokenHTTPError(
            statusCode: 400,
            errorCode: "invalid_grant",
            errorDescription: "Token has been expired or revoked."
        )
        expectTrue(revoked.isFatalAuthFailure, "invalid_grant is a fatal auth failure")

        let serverOutage = OAuthClient.classifyTokenHTTPError(
            statusCode: 503,
            errorCode: nil,
            errorDescription: nil
        )
        expectTrue(!serverOutage.isFatalAuthFailure, "HTTP 503 is transient and retryable")

        let rateLimited = OAuthClient.classifyTokenHTTPError(
            statusCode: 429,
            errorCode: "rate_limit_exceeded",
            errorDescription: nil
        )
        expectTrue(!rateLimited.isFatalAuthFailure, "HTTP 429 is transient and retryable")
    }

    private final class MockCredentialBackend: CredentialBackend, @unchecked Sendable {
        var stored: Data?
        var loadCount = 0
        var saveCount = 0
        var deleteCount = 0

        func loadData() throws -> Data? {
            loadCount += 1
            return stored
        }

        func saveData(_ data: Data) throws {
            saveCount += 1
            stored = data
        }

        func deleteData() throws {
            deleteCount += 1
            stored = nil
        }
    }

    private static func testCredentialStore() {
        let backend = MockCredentialBackend()
        let store = CredentialStore(backend: backend)

        let client = OAuthClientConfig(clientId: "cid-test", clientSecret: "sec-test")
        let tokens = OAuthTokens(
            accessToken: "acc-test",
            refreshToken: "ref-test",
            expiresAt: Date(timeIntervalSince1970: 1_900_000_000)
        )

        do {
            try store.saveOAuthClient(client)
            try store.saveTokens(tokens, for: "Alice@Example.com")

            expectEqual(try store.getOAuthClient(), client, "reads back OAuth client")
            expectEqual(try store.getTokens(for: "alice@example.com"), tokens, "reads back tokens case-insensitively")
            expectEqual(backend.loadCount, 1, "caches credentials in memory after first Keychain load")

            // Fresh store instance reads persisted JSON back from backend.
            let freshStore = CredentialStore(backend: backend)
            expectEqual(try freshStore.getOAuthClient(), client, "fresh store reads persisted OAuth client")
            expectEqual(try freshStore.getTokens(for: "alice@example.com"), tokens, "fresh store reads persisted tokens")

            try freshStore.deleteTokens(for: "alice@example.com")
            expectEqual(try freshStore.getTokens(for: "alice@example.com"), nil, "deletes tokens")
            expectEqual(backend.deleteCount, 0, "keeps Keychain item while OAuth client remains")

            try freshStore.deleteOAuthClient()
            expectEqual(try freshStore.getOAuthClient(), nil, "deletes OAuth client")
            expectEqual(backend.deleteCount, 1, "deletes Keychain item when all credentials are removed")
        } catch {
            failures.append("CredentialStore threw unexpected error: \(error)")
        }
    }
}
