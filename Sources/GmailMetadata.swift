import Foundation

struct GmailMetadata {
    let email: String
    private static let session = URLSession(configuration: .ephemeral)

    struct History: Decodable {
        struct Record: Decodable {
            struct Addition: Decodable {
                struct Reference: Decodable { let id: String }
                let message: Reference
            }
            let messagesAdded: [Addition]?
        }
        let historyId: String
        let history: [Record]?
        let nextPageToken: String?

        var ids: [String] {
            (history ?? []).flatMap { ($0.messagesAdded ?? []).map { $0.message.id } }
        }
    }

    struct Message: Decodable {
        struct Payload: Decodable {
            struct Header: Decodable { let name: String; let value: String }
            let headers: [Header]?
        }
        let labelIds: [String]?
        let payload: Payload?

        func summary(email: String, id: String) -> MailSummary? {
            guard let labelIds, labelIds.contains("INBOX"), labelIds.contains("UNREAD") else { return nil }
            func header(_ name: String) -> String? {
                payload?.headers?.first { $0.name.lowercased() == name }?.value
            }
            return MailSummary(accountEmail: email, uid: UInt32(id.suffix(8), radix: 16) ?? 0,
                               from: MIMEParser.friendlySender(from: header("from") ?? "Unknown sender"),
                               subject: MIMEParser.decodeRFC2047(header("subject") ?? ""),
                               messageId: MIMEParser.cleanMessageID(header("message-id")))
        }
    }

    enum Failure: Error { case missing, forbidden, unavailable }

    private func get<T: Decodable>(_ path: String, _ query: [URLQueryItem]) async throws -> T {
        var url = URLComponents(string: "https://gmail.googleapis.com/gmail/v1/users/me/" + path)!
        url.queryItems = query
        for refresh in [false, true] {
            let token = try await OAuthClient.validAccessToken(for: email, forceRefresh: refresh)
            var request = URLRequest(url: url.url!, timeoutInterval: 30)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            let (data, response) = try await Self.session.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: return try JSONDecoder().decode(T.self, from: data)
            case 401: continue
            case 403: throw Failure.forbidden
            case 404: throw Failure.missing
            default: throw Failure.unavailable
            }
        }
        throw OAuthError.authorizationRevoked("Gmail rejected the access token")
    }

    func poll(since cursor: String?) async throws -> (String, [MailSummary]) {
        var ids = [String]()
        var next: String?
        var latest: String?
        if let cursor {
            repeat {
                var query: [URLQueryItem] = [
                    .init(name: "startHistoryId", value: cursor),
                    .init(name: "historyTypes", value: "messageAdded"),
                    .init(name: "labelId", value: "INBOX"),
                    .init(name: "fields", value: "historyId,nextPageToken,history(messagesAdded(message(id)))")
                ]
                if let next { query.append(.init(name: "pageToken", value: next)) }
                let page: History
                do { page = try await get("history", query) }
                catch Failure.missing { return try await poll(since: nil) }
                ids = Array((ids + page.ids).suffix(5))
                next = page.nextPageToken
                latest = page.historyId
            } while next != nil
        }
        guard let latest else {
            let profile: History = try await get("profile", [.init(name: "fields", value: "historyId")])
            return (profile.historyId, [])
        }
        var result = [MailSummary]()
        var seen = Set<String>()
        for id in ids where seen.insert(id).inserted {
            do {
                let message: Message = try await get("messages/" + id, [
                    .init(name: "format", value: "metadata"),
                    .init(name: "fields", value: "labelIds,payload(headers)"),
                    .init(name: "metadataHeaders", value: "From"),
                    .init(name: "metadataHeaders", value: "Subject"),
                    .init(name: "metadataHeaders", value: "Message-ID")
                ])
                if let summary = message.summary(email: email, id: id) { result.append(summary) }
            } catch Failure.missing { continue }
        }
        return (latest, result)
    }
}
