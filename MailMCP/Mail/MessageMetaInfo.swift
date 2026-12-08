import Foundation

enum MessageAuthStatus: String, Sendable, Equatable {
    case pass
    case fail
    case softfail
    case neutral
    case none
    case unknown

    var label: String {
        switch self {
        case .pass: return "Pass"
        case .fail: return "Fail"
        case .softfail: return "Softfail"
        case .neutral: return "Neutral"
        case .none: return "None"
        case .unknown: return "Unknown"
        }
    }
}

struct MessageAuthSummary: Sendable, Equatable {
    var spf: MessageAuthStatus = .unknown
    var dkim: MessageAuthStatus = .unknown
    var dmarc: MessageAuthStatus = .unknown
    var rawAuthenticationResults: String?

    var hasAnySignal: Bool {
        spf != .unknown || dkim != .unknown || dmarc != .unknown
    }

    var hasFailure: Bool {
        spf == .fail || dkim == .fail || dmarc == .fail
    }

    var allPassed: Bool {
        let checked = [spf, dkim, dmarc].filter { $0 != .unknown && $0 != .none }
        return !checked.isEmpty && checked.allSatisfy { $0 == .pass }
    }
}

enum MessageStorageLevel: Sendable, Equatable {
    case notCached
    case headers
    case text
    case full
    case removedLocalCopy(EMLLevel)

    var shortLabel: String {
        switch self {
        case .notCached: return "Remote"
        case .headers: return "Headers"
        case .text: return "Text"
        case .full: return "Complete"
        case .removedLocalCopy: return "Kept Locally"
        }
    }

    var detailLabel: String {
        switch self {
        case .notCached: return "Not cached on this Mac"
        case .headers: return "Headers cached locally"
        case .text: return "Text cached locally (attachments on server)"
        case .full: return "Complete message cached locally (.eml)"
        case .removedLocalCopy(let level):
            switch level {
            case .full: return "Kept locally after server removal (complete)"
            case .text: return "Kept locally after server removal (text only)"
            case .headers: return "Kept locally after server removal (headers only)"
            }
        }
    }
}

struct MessageMetaInfo: Sendable, Equatable {
    var messageID: String
    var accountID: UUID
    var storageLevel: MessageStorageLevel = .notCached
    var localBytes: Int64?
    var serverRawBytes: Int64?
    var updatedAt: Date?
    var isPinned: Bool = false
    var folders: [String] = []
    var labels: [String] = []
    var nativeID: String?
    var contentKey: String?
    var rfcMessageID: String?
    var threadID: String?
    var inReplyTo: String?
    var replyTo: String?
    var returnPath: String?
    var listUnsubscribe: String?
    var authentication: MessageAuthSummary = MessageAuthSummary()
    var rawHeaderText: String?
    var hasRawSource: Bool = false

    /// User-friendly folder titles deduplicated and sorted sensibly.
    var displayFolders: [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for folder in folders where !folder.isEmpty {
            let title = MessageMetaParser.displayFolderTitle(folder)
            let key = title.lowercased()
            if seen.insert(key).inserted {
                out.append(title)
            }
        }
        return out
    }
}

/// Pure RFC 822 header & authentication parser (decoupled from SQLite and UI for fast unit testing).
enum MessageMetaParser {
    static func displayFolderTitle(_ name: String) -> String {
        switch name.uppercased() {
        case "INBOX": return "Inbox"
        case "SENT": return "Sent"
        case "DRAFT", "DRAFTS": return "Drafts"
        case "SPAM": return "Spam"
        case "TRASH": return "Trash"
        case "STARRED": return "Starred"
        case "IMPORTANT": return "Important"
        default:
            return name.split(separator: "/").last.map(String.init) ?? name
        }
    }
    static func parseHeaderBlock(_ rawPrefix: Data) -> (
        headers: [String: String],
        rawHeaderText: String
    ) {
        let block = EML.headerBlock(of: rawPrefix)
        let text = String(data: block, encoding: .utf8)
            ?? String(data: block, encoding: .isoLatin1)
            ?? ""
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = RFC822.parseHeaders(text)
        return (parsed, trimmed)
    }

    static func parseAuthentication(headers: [String: String]) -> MessageAuthSummary {
        var summary = MessageAuthSummary()
        let authResults = headers["authentication-results"]
            ?? headers["arc-authentication-results"]
        if let authResults, !authResults.isEmpty {
            summary.rawAuthenticationResults = authResults
            summary.spf = extractMechanism("spf", from: authResults)
            summary.dkim = extractMechanism("dkim", from: authResults)
            summary.dmarc = extractMechanism("dmarc", from: authResults)
        }
        if summary.spf == .unknown, let receivedSPF = headers["received-spf"] {
            let firstToken = receivedSPF
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0.isWhitespace || $0 == "(" || $0 == ";" })
                .first
                .map { String($0).lowercased() } ?? ""
            summary.spf = status(fromToken: firstToken)
        }
        return summary
    }

    static func extractMechanism(_ mechanism: String, from header: String) -> MessageAuthStatus {
        let lower = header.lowercased()
        let pattern = "(?:^|[\\s;])\(NSRegularExpression.escapedPattern(for: mechanism))\\s*=\\s*([a-z0-9_-]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return .unknown
        }
        let range = NSRange(lower.startIndex..<lower.endIndex, in: lower)
        let matches = regex.matches(in: lower, options: [], range: range)
        guard !matches.isEmpty else { return .unknown }

        // If multiple results exist (e.g. two DKIM signatures), prefer pass over fail/none.
        var best: MessageAuthStatus = .unknown
        for match in matches {
            guard match.numberOfRanges > 1,
                  let tokenRange = Range(match.range(at: 1), in: lower) else { continue }
            let token = String(lower[tokenRange])
            let parsed = status(fromToken: token)
            if parsed == .pass { return .pass }
            if best == .unknown || best == .none { best = parsed }
        }
        return best
    }

    static func status(fromToken token: String) -> MessageAuthStatus {
        switch token.lowercased() {
        case "pass", "bestguesspass": return .pass
        case "fail", "hardfail", "permerror", "temperror", "policy": return .fail
        case "softfail": return .softfail
        case "neutral": return .neutral
        case "none": return .none
        default: return .unknown
        }
    }

    static func cleanHeaderValue(_ value: String?) -> String? {
        guard let value else { return nil }
        let decoded = MIMEParser.decodeEncodedWords(value)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }
}
