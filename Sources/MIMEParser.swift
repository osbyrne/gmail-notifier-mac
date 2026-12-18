import Foundation

enum MIMEParser {
    private static let encodedWordRegex = try! NSRegularExpression(
        pattern: #"=\?([^?]+)\?([bBqQ])\?([^?]*)\?="#,
        options: []
    )

    static func decodeRFC2047(_ input: String) -> String {
        let nsInput = input as NSString
        let matches = encodedWordRegex.matches(
            in: input,
            options: [],
            range: NSRange(location: 0, length: nsInput.length)
        )
        guard !matches.isEmpty else {
            return input
        }

        var result = ""
        var cursor = 0
        var previousWasEncodedWord = false

        for match in matches {
            let matchRange = match.range
            if matchRange.location > cursor {
                let betweenRange = NSRange(location: cursor, length: matchRange.location - cursor)
                let betweenText = nsInput.substring(with: betweenRange)
                let isOnlyWhitespace = betweenText.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }
                if !(previousWasEncodedWord && isOnlyWhitespace) {
                    result.append(betweenText)
                }
            }

            let charset = nsInput.substring(with: match.range(at: 1))
            let encoding = nsInput.substring(with: match.range(at: 2)).uppercased()
            let payload = nsInput.substring(with: match.range(at: 3))

            if let decoded = decodeWord(charset: charset, encoding: encoding, payload: payload) {
                result.append(decoded)
            } else {
                result.append(nsInput.substring(with: matchRange))
            }

            cursor = matchRange.location + matchRange.length
            previousWasEncodedWord = true
        }

        if cursor < nsInput.length {
            result.append(nsInput.substring(from: cursor))
        }

        return result
    }

    private static func decodeWord(charset: String, encoding: String, payload: String) -> String? {
        let data: Data?
        switch encoding {
        case "B":
            data = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters])
        case "Q":
            data = decodeQuotedPrintableQ(payload)
        default:
            return nil
        }

        guard let bytes = data else {
            return nil
        }
        let stringEncoding = encodingForCharset(charset)
        if let decoded = String(data: bytes, encoding: stringEncoding) {
            return decoded
        }
        return String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .isoLatin1)
    }

    private static func decodeQuotedPrintableQ(_ input: String) -> Data {
        var bytes: [UInt8] = []
        let utf8 = Array(input.utf8)
        var i = 0
        while i < utf8.count {
            let byte = utf8[i]
            if byte == 0x5F { // '_'
                bytes.append(0x20) // ' '
                i += 1
            } else if byte == 0x3D, i + 2 < utf8.count, // '='
                      let hi = hexValue(utf8[i + 1]),
                      let lo = hexValue(utf8[i + 2]) {
                bytes.append((hi << 4) | lo)
                i += 3
            } else {
                bytes.append(byte)
                i += 1
            }
        }
        return Data(bytes)
    }

    private static func hexValue(_ ascii: UInt8) -> UInt8? {
        switch ascii {
        case 0x30...0x39: return ascii - 0x30
        case 0x41...0x46: return ascii - 0x41 + 10
        case 0x61...0x66: return ascii - 0x61 + 10
        default: return nil
        }
    }

    private static func encodingForCharset(_ charset: String) -> String.Encoding {
        let normalized = charset.trimmingCharacters(in: .whitespacesAndNewlines)
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(normalized as CFString)
        if cfEncoding != kCFStringEncodingInvalidId {
            let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
            return String.Encoding(rawValue: nsEncoding)
        }
        switch normalized.lowercased() {
        case "utf-8", "utf8":
            return .utf8
        case "iso-8859-1", "latin1", "latin-1", "iso_8859-1":
            return .isoLatin1
        case "windows-1252", "cp1252":
            return .windowsCP1252
        case "us-ascii", "ascii":
            return .ascii
        default:
            return .utf8
        }
    }

    static func parseHeaders(_ rawHeaderBlock: String) -> [String: String] {
        let normalized = rawHeaderBlock
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var unfoldedLines: [String] = []
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty {
                continue
            }
            if let first = line.first, first == " " || first == "\t", !unfoldedLines.isEmpty {
                let continuation = line.drop(while: { $0 == " " || $0 == "\t" })
                unfoldedLines[unfoldedLines.count - 1].append(" " + continuation)
            } else {
                unfoldedLines.append(String(line))
            }
        }

        var headers: [String: String] = [:]
        for line in unfoldedLines {
            guard let colonIndex = line.firstIndex(of: ":") else {
                continue
            }
            let name = line[..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
            let valueStart = line.index(after: colonIndex)
            let value = line[valueStart...].trimmingCharacters(in: .whitespacesAndNewlines)
            if headers[name] == nil {
                headers[name] = value
            }
        }
        return headers
    }

    static func friendlySender(from rawFrom: String) -> String {
        let decoded = decodeRFC2047(rawFrom).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decoded.isEmpty else {
            return "Unknown sender"
        }

        if let ltIndex = decoded.firstIndex(of: "<"), let gtIndex = decoded.lastIndex(of: ">"), ltIndex < gtIndex {
            let displayPart = decoded[..<ltIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            let unwrapped = stripSurroundingQuotes(displayPart)
            if !unwrapped.isEmpty {
                return unwrapped
            }
            let addressPart = decoded[decoded.index(after: ltIndex)..<gtIndex]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !addressPart.isEmpty {
                return addressPart
            }
        }

        return stripSurroundingQuotes(decoded)
    }

    private static func stripSurroundingQuotes(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") {
            text.removeFirst()
            text.removeLast()
            var unescaped = ""
            var escaping = false
            for ch in text {
                if escaping {
                    unescaped.append(ch)
                    escaping = false
                } else if ch == "\\" {
                    escaping = true
                } else {
                    unescaped.append(ch)
                }
            }
            if escaping {
                unescaped.append("\\")
            }
            text = unescaped
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanMessageID(_ rawMessageId: String?) -> String? {
        guard var value = rawMessageId?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if value.hasPrefix("<") {
            value.removeFirst()
        }
        if value.hasSuffix(">") {
            value.removeLast()
        }
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func gmailWebURL(accountEmail: String, messageId: String?) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "mail.google.com"
        components.path = "/mail/"
        components.queryItems = [URLQueryItem(name: "authuser", value: accountEmail)]

        if let cleanedId = cleanMessageID(messageId) {
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            let encodedId = cleanedId.addingPercentEncoding(withAllowedCharacters: allowed) ?? cleanedId
            components.percentEncodedFragment = "search/rfc822msgid:\(encodedId)"
        } else {
            components.fragment = "inbox"
        }

        return components.url ?? URL(string: "https://mail.google.com/mail/")!
    }
}
