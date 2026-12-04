import Foundation

/// Free text of a local search: groups of alternatives that must all match, plus excluded terms.
///
/// `invoice OR receipt "order confirmation"` means (invoice OR receipt) AND the phrase "order confirmation".
/// `(a b c)` and `{a b c}` are alternative groups; a leading `-` excludes a term.
struct TextQuery: Equatable, Sendable {
    var groups: [[String]] = []
    var excluded: [String] = []

    var isEmpty: Bool { groups.isEmpty && excluded.isEmpty }

    /// All alternatives, for callers that only need the words.
    var terms: [String] { groups.flatMap { $0 } }

    static func parse(_ raw: String) -> TextQuery {
        enum Token: Equatable {
            case term(String, negated: Bool)
            case or
            case open
            case close
        }
        var tokens: [Token] = []
        var current = ""
        var negated = false
        var characters = Array(raw)[...]

        func flush() {
            let word = current.trimmingCharacters(in: .whitespaces)
            current = ""
            defer { negated = false }
            guard !word.isEmpty else { return }
            if word == "OR" || word == "|" {
                tokens.append(.or)
            } else {
                tokens.append(.term(word, negated: negated))
            }
        }

        while let character = characters.popFirst() {
            switch character {
            case "\"":
                flush()
                var phrase = ""
                while let next = characters.popFirst(), next != "\"" {
                    phrase.append(next)
                }
                let trimmed = phrase.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { tokens.append(.term(trimmed, negated: negated)) }
                negated = false
            case "(", "{":
                flush()
                tokens.append(.open)
            case ")", "}":
                flush()
                tokens.append(.close)
            case "-" where current.isEmpty:
                negated = true
            case _ where character.isWhitespace:
                flush()
            default:
                current.append(character)
            }
        }
        flush()

        var query = TextQuery()
        var joinNext = false
        var index = 0
        while index < tokens.count {
            switch tokens[index] {
            case .term(let word, let isNegated):
                if isNegated {
                    query.excluded.append(word)
                } else if joinNext, !query.groups.isEmpty {
                    query.groups[query.groups.count - 1].append(word)
                } else {
                    query.groups.append([word])
                }
                joinNext = false
            case .or:
                joinNext = true
            case .open:
                var alternatives: [String] = []
                index += 1
                while index < tokens.count, tokens[index] != .close {
                    if case .term(let word, _) = tokens[index] { alternatives.append(word) }
                    index += 1
                }
                if !alternatives.isEmpty {
                    if joinNext, !query.groups.isEmpty {
                        query.groups[query.groups.count - 1].append(contentsOf: alternatives)
                    } else {
                        query.groups.append(alternatives)
                    }
                }
                joinNext = false
            case .close:
                break
            }
            index += 1
        }
        return query
    }

    /// The FTS5 MATCH expression, or nil when nothing searchable is left. Every term is matched as a phrase.
    var ftsExpression: String? {
        func phrase(_ term: String) -> String? {
            let safe = term.replacingOccurrences(of: "\"", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return safe.isEmpty ? nil : "\"\(safe)\""
        }
        let positive = groups.compactMap { group -> String? in
            let parts = group.compactMap(phrase)
            guard !parts.isEmpty else { return nil }
            return parts.count == 1 ? parts[0] : "(" + parts.joined(separator: " OR ") + ")"
        }
        guard !positive.isEmpty else { return nil }
        var expression = positive.joined(separator: " AND ")
        for term in excluded {
            if let part = phrase(term) { expression += " NOT \(part)" }
        }
        return expression
    }

    /// LIKE clauses over `columns` for when FTS can't be used.
    func likeClause(columns: [String]) -> (clauses: [String], bindings: [String]) {
        var clauses: [String] = []
        var bindings: [String] = []
        for group in groups where !group.isEmpty {
            var alternatives: [String] = []
            for term in group {
                alternatives.append("(" + columns.map { "LOWER(\($0)) LIKE ?" }.joined(separator: " OR ") + ")")
                bindings.append(contentsOf: Array(repeating: "%\(term.lowercased())%", count: columns.count))
            }
            clauses.append("(" + alternatives.joined(separator: " OR ") + ")")
        }
        for term in excluded {
            clauses.append("NOT (" + columns.map { "LOWER(\($0)) LIKE ?" }.joined(separator: " OR ") + ")")
            bindings.append(contentsOf: Array(repeating: "%\(term.lowercased())%", count: columns.count))
        }
        return (clauses, bindings)
    }
}

struct ParsedCacheQuery {
    var fromTokens: [String] = []
    var toTokens: [String] = []
    var subjectTokens: [String] = []
    var unreadOnly: Bool?
    var text = TextQuery()

    static func parse(_ raw: String) -> ParsedCacheQuery {
        var remaining = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ParsedCacheQuery()
        if remaining.isEmpty { return result }

        _ = takePrefixedToken(prefix: "in:", from: &remaining)
        while let token = takePrefixedToken(prefix: "from:", from: &remaining) {
            result.fromTokens.append(token)
        }
        while let token = takePrefixedToken(prefix: "to:", from: &remaining) {
            result.toTokens.append(token)
        }
        while let token = takePrefixedToken(prefix: "subject:", from: &remaining) {
            result.subjectTokens.append(token)
        }
        while let token = takePrefixedToken(prefix: "is:", from: &remaining) {
            if token.lowercased() == "unread" { result.unreadOnly = true }
            if token.lowercased() == "read" { result.unreadOnly = false }
        }
        remaining = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        if remaining.lowercased() == "unseen" {
            result.unreadOnly = true
            return result
        }
        result.text = TextQuery.parse(remaining)
        return result
    }
}
