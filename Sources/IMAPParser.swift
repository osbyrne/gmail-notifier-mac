import Foundation

struct IMAPRecord: Sendable, Equatable {
    var line: String
    var literals: [Data]

    init(line: String, literals: [Data] = []) {
        self.line = line
        self.literals = literals
    }
}

struct ParsedFetchMessage: Sendable, Equatable {
    let uid: UInt32
    let flags: [String]
    let rawHeaders: String
}

/// Byte-accurate IMAP response framer that handles `{N}\r\n<N bytes>` literals
/// without splitting on `\r\n` inside literal payloads.
struct IMAPStreamDecoder: Sendable {
    private var buffer = Data()
    private var currentLineParts: [String] = []
    private var currentLiterals: [Data] = []
    private var pendingLiteralBytes: Int?

    mutating func append(_ chunk: Data) -> [IMAPRecord] {
        buffer.append(chunk)
        var records: [IMAPRecord] = []

        while true {
            if let literalLength = pendingLiteralBytes {
                guard buffer.count >= literalLength else {
                    break
                }
                let literalData = buffer.prefix(literalLength)
                buffer.removeFirst(literalLength)
                currentLiterals.append(Data(literalData))
                pendingLiteralBytes = nil
                continue
            }

            guard let crlfRange = buffer.range(of: Data([0x0D, 0x0A])) else {
                break
            }

            let lineData = buffer[buffer.startIndex..<crlfRange.lowerBound]
            buffer.removeSubrange(buffer.startIndex..<crlfRange.upperBound)

            let lineString = String(data: lineData, encoding: .utf8)
                ?? String(data: lineData, encoding: .isoLatin1)
                ?? ""

            if let literalLength = IMAPParser.trailingLiteralByteCount(in: lineString) {
                currentLineParts.append(lineString)
                pendingLiteralBytes = literalLength
            } else {
                currentLineParts.append(lineString)
                let combinedLine = currentLineParts.joined(separator: " ")
                let record = IMAPRecord(line: combinedLine, literals: currentLiterals)
                records.append(record)
                currentLineParts.removeAll(keepingCapacity: true)
                currentLiterals.removeAll(keepingCapacity: true)
            }
        }

        return records
    }
}

enum IMAPParser {
    private static let trailingLiteralRegex = try! NSRegularExpression(pattern: #"\{(\d+)\}\+?$"#, options: [])
    private static let uidValidityRegex = try! NSRegularExpression(pattern: #"\[UIDVALIDITY\s+(\d+)\]"#, options: [.caseInsensitive])
    private static let uidNextRegex = try! NSRegularExpression(pattern: #"\[UIDNEXT\s+(\d+)\]"#, options: [.caseInsensitive])
    private static let fetchUIDRegex = try! NSRegularExpression(pattern: #"\bUID\s+(\d+)"#, options: [.caseInsensitive])
    private static let fetchFlagsRegex = try! NSRegularExpression(pattern: #"\bFLAGS\s+\(([^)]*)\)"#, options: [.caseInsensitive])
    private static let existsRegex = try! NSRegularExpression(pattern: #"^\*\s+(\d+)\s+EXISTS\b"#, options: [.caseInsensitive])

    static func xoauth2Payload(email: String, accessToken: String) -> String {
        let raw = "user=\(email)\u{01}auth=Bearer \(accessToken)\u{01}\u{01}"
        return Data(raw.utf8).base64EncodedString()
    }

    static func trailingLiteralByteCount(in line: String) -> Int? {
        let nsLine = line as NSString
        let range = NSRange(location: 0, length: nsLine.length)
        guard let match = trailingLiteralRegex.firstMatch(in: line, options: [], range: range) else {
            return nil
        }
        let countString = nsLine.substring(with: match.range(at: 1))
        return Int(countString)
    }

    static func parseSelectMetadata(_ lines: [String]) -> (uidValidity: UInt32?, uidNext: UInt32?) {
        var uidValidity: UInt32?
        var uidNext: UInt32?

        for line in lines {
            if uidValidity == nil, let value = firstUInt32Match(uidValidityRegex, in: line) {
                uidValidity = value
            }
            if uidNext == nil, let value = firstUInt32Match(uidNextRegex, in: line) {
                uidNext = value
            }
        }
        return (uidValidity, uidNext)
    }

    static func parseSearchUIDs(_ lines: [String]) -> [UInt32] {
        var uids: [UInt32] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.uppercased().hasPrefix("* SEARCH") else {
                continue
            }
            let suffix = trimmed.dropFirst("* SEARCH".count)
            for token in suffix.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                if let uid = UInt32(token) {
                    uids.append(uid)
                }
            }
        }
        return uids
    }

    static func parseExistsCount(in line: String) -> UInt32? {
        firstUInt32Match(existsRegex, in: line)
    }

    static func parseFetchResponse(_ records: [IMAPRecord]) -> [ParsedFetchMessage] {
        var messages: [ParsedFetchMessage] = []
        for record in records {
            let line = record.line
            guard line.hasPrefix("* "),
                  line.range(of: " FETCH ", options: .caseInsensitive) != nil,
                  let uid = firstUInt32Match(fetchUIDRegex, in: line) else {
                continue
            }

            var flags: [String] = []
            let nsLine = line as NSString
            if let match = fetchFlagsRegex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: nsLine.length)) {
                let rawFlags = nsLine.substring(with: match.range(at: 1))
                flags = rawFlags
                    .split(whereSeparator: { $0 == " " || $0 == "\t" })
                    .map { String($0) }
            }

            let rawHeaders: String
            if let headerData = record.literals.first {
                rawHeaders = String(data: headerData, encoding: .utf8)
                    ?? String(data: headerData, encoding: .isoLatin1)
                    ?? ""
            } else {
                rawHeaders = ""
            }

            messages.append(ParsedFetchMessage(uid: uid, flags: flags, rawHeaders: rawHeaders))
        }
        return messages
    }

    private static func firstUInt32Match(_ regex: NSRegularExpression, in text: String) -> UInt32? {
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else {
            return nil
        }
        return UInt32(nsText.substring(with: match.range(at: 1)))
    }
}
