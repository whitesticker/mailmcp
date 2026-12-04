import Foundation

/// Local tags: kept in `tags.sqlite` beside the index, never sent to a server. A tag on a message holds for every
/// copy of it (by content key); a tag on a conversation (by canonical thread key) also covers later replies.
/// Names compare case-insensitively, and `/` nests them: `tag:work` also finds `work/acme`.
enum TagName {
    static let maxLength = 80

    /// The display form: trimmed, inner spaces collapsed, empty path parts dropped. Nil when nothing is left.
    static func clean(_ raw: String) -> String? {
        let parts = raw.split(separator: "/").map { part in
            part.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.filter { !$0.isEmpty }
        let name = parts.joined(separator: "/")
        return name.isEmpty ? nil : name
    }

    static func key(_ name: String) -> String {
        (clean(name) ?? name).lowercased()
    }

    /// The cleaned name, or an error saying what is wrong with it.
    static func validated(_ raw: String) throws -> String {
        guard let name = clean(raw) else {
            throw MailMCPError.invalidInput("A tag name can't be empty.")
        }
        guard name.count <= maxLength else {
            throw MailMCPError.invalidInput("Tag names are at most \(maxLength) characters.")
        }
        guard !name.contains("\""), !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw MailMCPError.invalidInput("Tag names can't contain quotes or control characters.")
        }
        return name
    }
}

enum TagColor: String, CaseIterable, Codable, Sendable {
    case red, orange, yellow, green, mint, teal, blue, indigo, purple, pink, brown, gray

    static func parse(_ raw: String?) throws -> TagColor? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty, raw != "none" else { return nil }
        guard let color = TagColor(rawValue: raw == "grey" ? "gray" : raw) else {
            throw MailMCPError.invalidInput("Unknown tag color \(raw). Use one of: \(allCases.map(\.rawValue).joined(separator: ", ")), or none.")
        }
        return color
    }
}

struct TagSummary: Codable, Hashable, Sendable, Identifiable {
    var id: String { name.lowercased() }
    var name: String
    var color: TagColor?
    /// Messages tagged one by one (each counted once however many folders hold it), that are still stored.
    var messages: Int
    /// Conversations tagged as a whole.
    var conversations: Int
}

struct TagChange: Codable, Sendable {
    var messages = 0
    var conversations = 0
    var notFound: [String] = []
}
