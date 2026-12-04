import Foundation

struct FolderSearchSpec: Sendable {
    var query: String
    var mailboxes: [String]
    var after: Date?
    var before: Date?
    var limit: Int
}

struct MailSearchQuery: Sendable {
    var text: String
    var mailbox: String?
    var after: Date?
    var before: Date?

    static func parse(_ raw: String) -> MailSearchQuery {
        var remaining = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var mailbox: String?
        var after: Date?
        var before: Date?
        if let token = takePrefixedToken(prefix: "in:", from: &remaining) {
            mailbox = token
        }
        if let token = takePrefixedToken(prefix: "after:", from: &remaining) {
            after = parseDate(token)
        }
        if let token = takePrefixedToken(prefix: "before:", from: &remaining) {
            before = parseDate(token)
        }
        return MailSearchQuery(text: remaining.trimmingCharacters(in: .whitespacesAndNewlines), mailbox: mailbox, after: after, before: before)
    }

    static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withFullDate, .withDashSeparatorInDate]
        if let date = iso.date(from: String(trimmed.prefix(10))) {
            return date
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["yyyy-MM-dd", "yyyy/MM/dd", "MMM d, yyyy", "MMMM d, yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }
        return ISO8601DateFormatter().date(from: trimmed)
    }

    static func gmailDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy/MM/dd"
        return formatter.string(from: date)
    }
}

enum MailSearchStatus {
    static let ok = "ok"
    static let noMatches = "no_matches"
    static let partial = "partial"
    static let incomplete = "incomplete"
}

func takePrefixedToken(prefix: String, from remaining: inout String) -> String? {
    guard let range = remaining.range(of: prefix, options: .caseInsensitive) else { return nil }
    var index = range.upperBound
    while index < remaining.endIndex, remaining[index].isWhitespace {
        index = remaining.index(after: index)
    }
    guard index < remaining.endIndex else {
        remaining.removeSubrange(range.lowerBound..<remaining.endIndex)
        remaining = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        return nil
    }
    let value: String
    let consumedEnd: String.Index
    if remaining[index] == "\"" {
        let innerStart = remaining.index(after: index)
        if let close = remaining[innerStart...].firstIndex(of: "\"") {
            value = String(remaining[innerStart..<close])
            consumedEnd = remaining.index(after: close)
        } else {
            value = String(remaining[innerStart...])
            consumedEnd = remaining.endIndex
        }
    } else {
        var end = index
        while end < remaining.endIndex, !remaining[end].isWhitespace {
            end = remaining.index(after: end)
        }
        value = String(remaining[index..<end])
        consumedEnd = end
    }
    remaining.removeSubrange(range.lowerBound..<consumedEnd)
    remaining = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
}
