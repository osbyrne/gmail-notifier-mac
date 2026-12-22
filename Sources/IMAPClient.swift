import Foundation
import Network

enum IMAPError: Error, LocalizedError {
    case connectionFailed(String)
    case timeout
    case endOfStream
    case protocolError(String)
    case authenticationFailed(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .connectionFailed(let msg):
            return "Connection failed: \(msg)"
        case .timeout:
            return "IMAP operation timed out"
        case .endOfStream:
            return "IMAP connection closed by server"
        case .protocolError(let msg):
            return "IMAP protocol error: \(msg)"
        case .authenticationFailed(let msg):
            return "Authentication failed: \(msg)"
        case .commandFailed(let msg):
            return "IMAP command failed: \(msg)"
        }
    }
}

/// Thread-safe TLS IMAP connection over Network.framework serialized on an internal DispatchQueue.
final class IMAPConnection: @unchecked Sendable {
    private let host: String
    private let port: NWEndpoint.Port
    private let queue: DispatchQueue
    private var connection: NWConnection?
    private var decoder = IMAPStreamDecoder()

    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var connectTimeoutTimer: DispatchSourceTimer?
    private var recordWaiter: CheckedContinuation<IMAPRecord, Error>?
    private var recordTimeoutTimer: DispatchSourceTimer?
    private var bufferedRecords: [IMAPRecord] = []
    private var terminalError: Error?
    private var tagCounter: Int = 0
    private var isClosed = false

    init(host: String = "imap.gmail.com", port: UInt16 = 993) {
        self.host = host
        self.port = NWEndpoint.Port(rawValue: port) ?? .imaps
        self.queue = DispatchQueue(label: "com.osbyrne.gmail-notifier.imap.\(UUID().uuidString)")
    }

    func connect(timeoutSeconds: TimeInterval = 30) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                if self.isClosed {
                    continuation.resume(throwing: IMAPError.endOfStream)
                    return
                }

                let parameters = NWParameters.tls
                let conn = NWConnection(
                    host: NWEndpoint.Host(self.host),
                    port: self.port,
                    using: parameters
                )
                self.connection = conn
                self.readyWaiter = continuation

                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler { [weak self] in
                    guard let self, let waiter = self.readyWaiter else { return }
                    self.connectTimeoutTimer = nil
                    self.readyWaiter = nil
                    self.terminalError = IMAPError.timeout
                    waiter.resume(throwing: IMAPError.timeout)
                    self.forceCancelOnQueue()
                }
                self.connectTimeoutTimer?.cancel()
                self.connectTimeoutTimer = timer
                timer.resume()

                conn.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.connectTimeoutTimer?.cancel()
                        self.connectTimeoutTimer = nil
                        if let waiter = self.readyWaiter {
                            self.readyWaiter = nil
                            waiter.resume()
                        }
                        self.startReceivingOnQueue()
                    case .failed(let nwError):
                        self.connectTimeoutTimer?.cancel()
                        self.connectTimeoutTimer = nil
                        let err = IMAPError.connectionFailed(nwError.localizedDescription)
                        self.failAllOnQueue(err)
                    case .cancelled:
                        self.connectTimeoutTimer?.cancel()
                        self.connectTimeoutTimer = nil
                        self.failAllOnQueue(IMAPError.endOfStream)
                    default:
                        break
                    }
                }

                conn.start(queue: self.queue)
            }
        }
    }

    func readGreeting(timeoutSeconds: TimeInterval = 30) async throws -> IMAPRecord {
        let record = try await readRecord(timeoutSeconds: timeoutSeconds)
        let upper = record.line.uppercased()
        if upper.hasPrefix("* BYE") {
            throw IMAPError.connectionFailed(record.line)
        }
        return record
    }

    func sendCommand(_ command: String, timeoutSeconds: TimeInterval = 30) async throws -> [IMAPRecord] {
        let tag = nextTag()
        try await writeLine("\(tag) \(command)")

        var responses: [IMAPRecord] = []
        while true {
            let record = try await readRecord(timeoutSeconds: timeoutSeconds)
            responses.append(record)

            if record.line.hasPrefix("\(tag) ") {
                let rest = record.line.dropFirst(tag.count + 1)
                let upper = rest.uppercased()
                if upper.hasPrefix("OK") {
                    return responses
                } else if upper.contains("AUTHENTICATIONFAILED") || upper.contains("INVALIDCREDENTIALS") {
                    throw IMAPError.authenticationFailed(String(rest))
                } else {
                    throw IMAPError.commandFailed(String(rest))
                }
            }
        }
    }

    func authenticateXOAuth2(email: String, accessToken: String, timeoutSeconds: TimeInterval = 30) async throws {
        let tag = nextTag()
        let payload = IMAPParser.xoauth2Payload(email: email, accessToken: accessToken)
        try await writeLine("\(tag) AUTHENTICATE XOAUTH2 \(payload)")

        while true {
            let record = try await readRecord(timeoutSeconds: timeoutSeconds)
            if record.line.hasPrefix("+") {
                // Gmail sends a base64 error challenge on failure; send empty line so it completes with tagged NO.
                try await writeLine("")
                continue
            }
            if record.line.hasPrefix("\(tag) ") {
                let rest = record.line.dropFirst(tag.count + 1)
                if rest.uppercased().hasPrefix("OK") {
                    return
                }
                throw IMAPError.authenticationFailed(String(rest))
            }
        }
    }

    func startIdle(timeoutSeconds: TimeInterval = 30) async throws -> (tag: String, sawExists: Bool) {
        let tag = nextTag()
        try await writeLine("\(tag) IDLE")

        var sawExists = false
        while true {
            let record = try await readRecord(timeoutSeconds: timeoutSeconds)
            if record.line.hasPrefix("+") {
                return (tag, sawExists)
            }
            if IMAPParser.parseExistsCount(in: record.line) != nil {
                sawExists = true
            }
            if record.line.uppercased().hasPrefix("* BYE") {
                throw IMAPError.endOfStream
            }
            if record.line.hasPrefix("\(tag) ") {
                let rest = String(record.line.dropFirst(tag.count + 1))
                throw IMAPError.commandFailed(rest)
            }
        }
    }

    func finishIdle(tag: String, timeoutSeconds: TimeInterval = 30) async throws -> [IMAPRecord] {
        try await writeLine("DONE")
        var responses: [IMAPRecord] = []
        while true {
            let record = try await readRecord(timeoutSeconds: timeoutSeconds)
            responses.append(record)
            if record.line.hasPrefix("\(tag) ") {
                let rest = record.line.dropFirst(tag.count + 1)
                if rest.uppercased().hasPrefix("OK") {
                    return responses
                }
                throw IMAPError.commandFailed(String(rest))
            }
        }
    }

    func readRecord(timeoutSeconds: TimeInterval) async throws -> IMAPRecord {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<IMAPRecord, Error>) in
            queue.async { [self] in
                if !self.bufferedRecords.isEmpty {
                    let next = self.bufferedRecords.removeFirst()
                    continuation.resume(returning: next)
                    return
                }
                if let err = self.terminalError {
                    continuation.resume(throwing: err)
                    return
                }
                if self.isClosed {
                    continuation.resume(throwing: IMAPError.endOfStream)
                    return
                }

                self.recordWaiter = continuation
                self.recordTimeoutTimer?.cancel()

                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.recordTimeoutTimer = nil
                    if let waiter = self.recordWaiter {
                        self.recordWaiter = nil
                        waiter.resume(throwing: IMAPError.timeout)
                    }
                }
                self.recordTimeoutTimer = timer
                timer.resume()
            }
        }
    }

    func close() {
        queue.async {
            self.isClosed = true
            self.failAllOnQueue(IMAPError.endOfStream)
            self.forceCancelOnQueue()
        }
    }

    private func nextTag() -> String {
        queue.sync {
            tagCounter += 1
            return String(format: "A%04d", tagCounter)
        }
    }

    private func writeLine(_ line: String) async throws {
        guard let data = (line + "\r\n").data(using: .utf8) else {
            throw IMAPError.protocolError("Failed to encode IMAP command")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.isClosed, let conn = self.connection else {
                    continuation.resume(throwing: self.terminalError ?? IMAPError.endOfStream)
                    return
                }
                conn.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: IMAPError.connectionFailed(error.localizedDescription))
                    } else {
                        continuation.resume()
                    }
                })
            }
        }
    }

    private func startReceivingOnQueue() {
        guard !isClosed, let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if let content, !content.isEmpty {
                let records = self.decoder.append(content)
                for record in records {
                    if let waiter = self.recordWaiter {
                        self.recordWaiter = nil
                        self.recordTimeoutTimer?.cancel()
                        self.recordTimeoutTimer = nil
                        waiter.resume(returning: record)
                    } else {
                        self.bufferedRecords.append(record)
                    }
                }
            }

            if let error {
                self.failAllOnQueue(IMAPError.connectionFailed(error.localizedDescription))
                return
            }
            if isComplete {
                self.failAllOnQueue(IMAPError.endOfStream)
                return
            }
            self.startReceivingOnQueue()
        }
    }

    private func failAllOnQueue(_ error: Error) {
        if terminalError == nil {
            terminalError = error
        }
        connectTimeoutTimer?.cancel()
        connectTimeoutTimer = nil
        recordTimeoutTimer?.cancel()
        recordTimeoutTimer = nil
        if let waiter = readyWaiter {
            readyWaiter = nil
            waiter.resume(throwing: error)
        }
        if let waiter = recordWaiter {
            recordWaiter = nil
            waiter.resume(throwing: error)
        }
    }

    private func forceCancelOnQueue() {
        isClosed = true
        connection?.cancel()
        connection = nil
    }
}

actor IMAPAccountMonitor {
    private let account: AccountConfig
    private let stateStore: StateStore
    private let onStatusChange: @Sendable (String, ConnectionStatus) -> Void
    private let onNewMail: @Sendable (MailSummary) -> Void

    private var runTask: Task<Void, Never>?
    private var activeConnection: IMAPConnection?
    private var isStopped = false
    private var isPaused = false

    private let idleRefreshSeconds: TimeInterval = 25 * 60
    private let catchupMaxMessages = 5

    init(
        account: AccountConfig,
        stateStore: StateStore,
        onStatusChange: @escaping @Sendable (String, ConnectionStatus) -> Void,
        onNewMail: @escaping @Sendable (MailSummary) -> Void
    ) {
        self.account = account
        self.stateStore = stateStore
        self.onStatusChange = onStatusChange
        self.onNewMail = onNewMail
    }

    func start() {
        guard runTask == nil else { return }
        isStopped = false
        runTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    func stop() {
        isStopped = true
        activeConnection?.close()
        activeConnection = nil
        runTask?.cancel()
        runTask = nil
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        if paused {
            activeConnection?.close()
            activeConnection = nil
            onStatusChange(account.email, .paused)
        } else {
            triggerReconnect()
        }
    }

    func triggerReconnect() {
        guard !isStopped, !isPaused else { return }
        activeConnection?.close()
        activeConnection = nil
        if runTask == nil {
            runTask = Task { [weak self] in
                await self?.runLoop()
            }
        }
    }

    private func runLoop() async {
        defer {
            runTask = nil
        }

        let backoffDelays: [UInt64] = [2, 5, 15, 30, 60]
        var attempt = 0

        while !isStopped && !Task.isCancelled {
            if isPaused {
                onStatusChange(account.email, .paused)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }

            do {
                if try CredentialStore.getTokens(for: account.email)?.metadataOnly == true {
                    let cursor = await stateStore.state(for: account.email)?.historyId
                    let (latest, messages) = try await GmailMetadata(email: account.email).poll(since: cursor)
                    try Task.checkCancellation()
                    guard !isPaused, !isStopped else { continue }
                    if latest != cursor { try await stateStore.updateHistory(email: account.email, id: latest) }
                    onStatusChange(account.email, .connected)
                    for message in messages { onNewMail(message) }
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } else {
                    try await runSingleSession()
                }
                attempt = 0
            } catch is CancellationError {
                break
            } catch GmailMetadata.Failure.forbidden {
                onStatusChange(account.email, .reconnecting("Gmail API access denied, retry in 60s"))
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            } catch let error as IMAPError {
                if case .authenticationFailed(let msg) = error {
                    logError("[\(account.email)] \(msg)")
                    onStatusChange(account.email, .authFailed("Sign in again"))
                    break
                }
                if isStopped || isPaused {
                    continue
                }
                let delay = backoffDelays[min(attempt, backoffDelays.count - 1)]
                attempt += 1
                logError("[\(account.email)] \(error.localizedDescription); retrying in \(delay)s")
                onStatusChange(account.email, .reconnecting("retry in \(delay)s"))
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            } catch let error as OAuthError {
                if error.isFatalAuthFailure {
                    logError("[\(account.email)] \(error.localizedDescription)")
                    onStatusChange(account.email, .authFailed("Sign in again"))
                    break
                }
                if isStopped || isPaused {
                    continue
                }
                let delay = backoffDelays[min(attempt, backoffDelays.count - 1)]
                attempt += 1
                logError("[\(account.email)] \(error.localizedDescription); retrying in \(delay)s")
                onStatusChange(account.email, .reconnecting("retry in \(delay)s"))
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            } catch {
                if isStopped || isPaused {
                    continue
                }
                let delay = backoffDelays[min(attempt, backoffDelays.count - 1)]
                attempt += 1
                logError("[\(account.email)] \(error.localizedDescription); retrying in \(delay)s")
                onStatusChange(account.email, .reconnecting("retry in \(delay)s"))
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            }
        }
    }

    private func openAuthenticatedConnection() async throws -> IMAPConnection {
        for attempt in 0..<2 {
            let accessToken = try await OAuthClient.validAccessToken(
                for: account.email,
                forceRefresh: attempt == 1
            )
            let conn = IMAPConnection()
            do {
                try await conn.connect(timeoutSeconds: 30)
                _ = try await conn.readGreeting(timeoutSeconds: 30)
                try await conn.authenticateXOAuth2(email: account.email, accessToken: accessToken, timeoutSeconds: 30)
                return conn
            } catch IMAPError.authenticationFailed(let msg) where attempt == 0 {
                conn.close()
                logError("[\(account.email)] XOAUTH2 failed (\(msg)); refreshing OAuth token")
                continue
            } catch {
                conn.close()
                throw error
            }
        }
        throw IMAPError.authenticationFailed("XOAUTH2 authentication failed")
    }

    private func runSingleSession() async throws {
        onStatusChange(account.email, .connecting)

        let conn = try await openAuthenticatedConnection()
        activeConnection = conn
        defer {
            conn.close()
            if activeConnection === conn {
                activeConnection = nil
            }
        }

        let selectRecords = try await conn.sendCommand("SELECT INBOX", timeoutSeconds: 30)
        let metadata = IMAPParser.parseSelectMetadata(selectRecords.map(\.line))
        guard let uidValidity = metadata.uidValidity, let uidNext = metadata.uidNext else {
            throw IMAPError.protocolError("Missing UIDVALIDITY/UIDNEXT from SELECT INBOX")
        }

        try await syncBaselineOrCatchUp(conn: conn, uidValidity: uidValidity, uidNext: uidNext)
        onStatusChange(account.email, .connected)

        while !isStopped && !isPaused && !Task.isCancelled {
            let idleStart = try await conn.startIdle(timeoutSeconds: 30)
            let idleTag = idleStart.tag
            var shouldCheckNewMail = idleStart.sawExists

            while !shouldCheckNewMail && !isStopped && !isPaused && !Task.isCancelled {
                do {
                    let record = try await conn.readRecord(timeoutSeconds: idleRefreshSeconds)
                    if IMAPParser.parseExistsCount(in: record.line) != nil {
                        shouldCheckNewMail = true
                        break
                    }
                    if record.line.uppercased().hasPrefix("* BYE") {
                        throw IMAPError.endOfStream
                    }
                } catch IMAPError.timeout {
                    // Refresh IDLE before Gmail's 29-minute inactivity cutoff.
                    break
                }
            }

            let doneRecords = try await conn.finishIdle(tag: idleTag, timeoutSeconds: 30)
            if doneRecords.contains(where: { IMAPParser.parseExistsCount(in: $0.line) != nil }) {
                shouldCheckNewMail = true
            }

            if shouldCheckNewMail {
                try await fetchAndNotifyNewMail(conn: conn, uidValidity: uidValidity)
            } else {
                _ = try await conn.sendCommand("NOOP", timeoutSeconds: 30)
            }
        }
    }

    private func syncBaselineOrCatchUp(conn: IMAPConnection, uidValidity: UInt32, uidNext: UInt32) async throws {
        let baselineUid = uidNext > 0 ? uidNext - 1 : 0
        guard let saved = await stateStore.state(for: account.email),
              saved.uidValidity == uidValidity else {
            try await stateStore.update(email: account.email, uidValidity: uidValidity, lastSeenUid: baselineUid)
            return
        }

        if uidNext > saved.lastSeenUid + 1 {
            try await fetchAndNotifyNewMail(conn: conn, uidValidity: uidValidity)
        }
    }

    private func fetchAndNotifyNewMail(conn: IMAPConnection, uidValidity: UInt32) async throws {
        let saved = await stateStore.state(for: account.email)
        let lastSeenUid = saved?.uidValidity == uidValidity ? saved?.lastSeenUid ?? 0 : 0
        let startUid = lastSeenUid + 1

        let searchRecords = try await conn.sendCommand("UID SEARCH UID \(startUid):* UNSEEN", timeoutSeconds: 30)
        let candidateUIDs = IMAPParser.parseSearchUIDs(searchRecords.map(\.line))
            .filter { $0 > lastSeenUid }
            .sorted()

        guard !candidateUIDs.isEmpty else {
            return
        }

        let uidsToFetch = Array(candidateUIDs.suffix(catchupMaxMessages))
        let uidList = uidsToFetch.map(String.init).joined(separator: ",")
        let fetchRecords = try await conn.sendCommand(
            "UID FETCH \(uidList) (UID FLAGS BODY.PEEK[HEADER.FIELDS (FROM SUBJECT MESSAGE-ID)])",
            timeoutSeconds: 30
        )

        let parsedMessages = IMAPParser.parseFetchResponse(fetchRecords)
            .sorted { $0.uid < $1.uid }

        var maxSeen = lastSeenUid
        for message in parsedMessages where message.uid > lastSeenUid {
            maxSeen = max(maxSeen, message.uid)
            let isAlreadySeen = message.flags.contains { $0.caseInsensitiveCompare("\\Seen") == .orderedSame }
            if isAlreadySeen {
                continue
            }

            let headers = MIMEParser.parseHeaders(message.rawHeaders)
            let rawFrom = headers["from"] ?? ""
            let rawSubject = headers["subject"] ?? ""
            let rawMessageId = headers["message-id"]

            let summary = MailSummary(
                accountEmail: account.email,
                uid: message.uid,
                from: MIMEParser.friendlySender(from: rawFrom),
                subject: MIMEParser.decodeRFC2047(rawSubject),
                messageId: rawMessageId
            )
            onNewMail(summary)
        }

        if let highestCandidate = candidateUIDs.last {
            maxSeen = max(maxSeen, highestCandidate)
        }
        if maxSeen > lastSeenUid {
            try await stateStore.update(email: account.email, uidValidity: uidValidity, lastSeenUid: maxSeen)
        }
    }

    private func logError(_ message: String) {
        if let data = ("[GmailNotifier] \(message)\n").data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
