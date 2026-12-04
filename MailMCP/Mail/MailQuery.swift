import Foundation

/// A local search in Gmail's syntax: every clause must hold, and a clause holds when any of its terms does.
///
/// `invoice OR receipt from:(alice bob) -in:trash has:attachment` is (invoice OR receipt) AND (from alice OR bob)
/// AND not in Trash AND has an attachment. Parentheses and braces list alternatives, also after an operator.
/// A leading `-` negates a word, a phrase, an operator or a group. Top-level `in:` picks the folders searched.
struct MailQuery: Equatable, Sendable {
    enum Atom: Equatable, Sendable {
        case text(String)
        case from(String)
        case to(String)
        case cc(String)
        case bcc(String)
        case subject(String)
        case unread
        case starred
        case attachment
        case filename(String)
        case userLabels
        case label(String)
        case larger(Int64)
        case smaller(Int64)
        case after(Date)
        case before(Date)
        case messageID(String)
        case tag(String)
    }

    struct Term: Equatable, Sendable {
        var atom: Atom
        var negated = false
    }

    var clauses: [[Term]] = []
    /// Folders named by top-level `in:`, in the form `mailbox` accepts; empty leaves the choice to the caller.
    var mailboxes: [String] = []

    var isEmpty: Bool { clauses.isEmpty }

    var hasText: Bool {
        clauses.contains { $0.contains { if case .text = $0.atom { return true } else { return false } } }
    }

    /// True when the query reads attachment names, which headers-only messages don't have.
    var readsAttachments: Bool {
        clauses.contains { clause in
            clause.contains {
                switch $0.atom {
                case .attachment, .filename: return true
                default: return false
                }
            }
        }
    }

    static let supportedOperators = "from: to: cc: bcc: subject: label: in: is:unread is:read is:starred has:attachment has:userlabels has:nouserlabels filename: larger: smaller: size: after: before: older: newer: older_than: newer_than: rfc822msgid: tag:"

    /// Strict parsing for agents: an operator this search can't answer is an error naming it.
    static func parse(_ raw: String) throws -> MailQuery {
        var parser = Parser(raw, strict: true)
        return try parser.run()
    }

    /// For the app's search field: anything not understood is searched as words.
    static func lenient(_ raw: String) -> MailQuery {
        var parser = Parser(raw, strict: false)
        return (try? parser.run()) ?? MailQuery()
    }

    // MARK: - Parsing

    private enum Token: Equatable {
        case word(String, negated: Bool)
        case phrase(String, negated: Bool)
        case op(name: String, values: [String], negated: Bool)
        case open(negated: Bool)
        case close
        case or
    }

    private static let operatorNames: Set<String> = [
        "from", "to", "cc", "bcc", "subject", "label", "in", "is", "has", "filename",
        "larger", "smaller", "size", "after", "before", "older", "newer", "older_than", "newer_than",
        "rfc822msgid", "tag", "list", "deliveredto", "category",
    ]

    private struct Parser {
        let characters: [Character]
        let strict: Bool
        var index = 0
        var query = MailQuery()

        init(_ raw: String, strict: Bool) {
            characters = Array(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            self.strict = strict
        }

        mutating func run() throws -> MailQuery {
            if String(characters).lowercased() == "unseen" {
                return MailQuery(clauses: [[Term(atom: .unread)]])
            }
            let tokens = try tokenize()
            var position = 0
            var joinNext = false
            while position < tokens.count {
                let token = tokens[position]
                position += 1
                switch token {
                case .or:
                    joinNext = !query.clauses.isEmpty
                    continue
                case .close:
                    continue
                case .op(let name, let values, false) where name == "in" && !joinNext && tokens[safe: position] != .or:
                    try scope(values)
                    continue
                default:
                    break
                }
                var units: [[Term]]
                if case .open(let negated) = token {
                    var alternatives: [Term] = []
                    while position < tokens.count, tokens[position] != .close {
                        if case .open = tokens[position] {
                            position += 1
                            continue
                        }
                        if tokens[position] != .or {
                            alternatives += try terms(tokens[position]).flatMap { $0 }
                        }
                        position += 1
                    }
                    position += 1
                    guard !alternatives.isEmpty else { continue }
                    units = negated ? alternatives.map { [negate($0)] } : [alternatives]
                } else {
                    units = try terms(token)
                }
                guard !units.isEmpty else { continue }
                if joinNext, units.count == 1, !query.clauses.isEmpty {
                    query.clauses[query.clauses.count - 1] += units[0]
                } else {
                    query.clauses += units
                }
                joinNext = false
            }
            return query
        }

        private func negate(_ term: Term) -> Term {
            Term(atom: term.atom, negated: !term.negated)
        }

        private mutating func scope(_ values: [String]) throws {
            for value in values {
                let lower = value.lowercased()
                if lower == "starred" {
                    query.clauses.append([Term(atom: .starred)])
                } else if !query.mailboxes.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
                    query.mailboxes.append(lower == "anywhere" ? "everywhere" : value)
                }
            }
        }

        /// Clauses for one token: one clause of alternatives, or one clause per value when negated.
        private func terms(_ token: Token) throws -> [[Term]] {
            switch token {
            case .word(let word, let negated), .phrase(let word, let negated):
                return [[Term(atom: .text(word), negated: negated)]]
            case .op(let name, let values, let negated):
                var alternatives: [Term] = []
                for value in values {
                    guard let term = try atom(name, value) else {
                        alternatives.append(Term(atom: .text("\(name):\(value)")))
                        continue
                    }
                    alternatives.append(term)
                }
                if alternatives.isEmpty { return [] }
                return negated ? alternatives.map { [negate($0)] } : [alternatives]
            case .open, .close, .or:
                return []
            }
        }

        /// The term for `name:value`; nil (lenient only) to search it as words instead.
        private func atom(_ name: String, _ raw: String) throws -> Term? {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = value.lowercased()
            func reject(_ message: String) throws -> Term? {
                if strict { throw MailMCPError.invalidInput(message) }
                return nil
            }
            switch name {
            case "from": return Term(atom: .from(value))
            case "to": return Term(atom: .to(value))
            case "cc": return Term(atom: .cc(value))
            case "bcc": return Term(atom: .bcc(value))
            case "subject": return Term(atom: .subject(value))
            case "filename": return Term(atom: .filename(value))
            case "rfc822msgid": return Term(atom: .messageID(value))
            case "tag": return Term(atom: .tag(value))
            case "in", "label":
                switch lower {
                case "starred": return Term(atom: .starred)
                case "unread": return Term(atom: .unread)
                case "read": return Term(atom: .unread, negated: true)
                default: return Term(atom: .label(value))
                }
            case "is":
                switch lower {
                case "unread", "unseen": return Term(atom: .unread)
                case "read", "seen": return Term(atom: .unread, negated: true)
                case "starred", "flagged": return Term(atom: .starred)
                case "unstarred", "unflagged": return Term(atom: .starred, negated: true)
                default:
                    return try reject("is:\(value) isn't supported by local search; use is:unread, is:read or is:starred.")
                }
            case "has":
                switch lower {
                case "attachment", "attachments": return Term(atom: .attachment)
                case "userlabels": return Term(atom: .userLabels)
                case "nouserlabels": return Term(atom: .userLabels, negated: true)
                default:
                    return try reject("has:\(value) isn't supported by local search; use has:attachment (with filename: for a type, like filename:pdf), has:userlabels or has:nouserlabels.")
                }
            case "larger", "size", "smaller":
                guard let bytes = MailQuery.bytes(lower) else {
                    return try reject("\(name):\(value) needs a size like 500K, 10M or 2000000.")
                }
                return Term(atom: name == "smaller" ? .smaller(bytes) : .larger(bytes))
            case "after", "newer", "before", "older":
                guard let date = MailQuery.date(value) else {
                    return try reject("\(name):\(value) needs a date like 2026/03/01, 2026-03-01 or seconds since 1970.")
                }
                return Term(atom: name == "after" || name == "newer" ? .after(date) : .before(date))
            case "older_than", "newer_than":
                guard let date = MailQuery.ago(lower) else {
                    return try reject("\(name):\(value) needs an age like 3d, 2w, 6m or 1y.")
                }
                return Term(atom: name == "newer_than" ? .after(date) : .before(date))
            default:
                return try reject("\(name): isn't available in local search (it needs Gmail's server index). Supported: \(MailQuery.supportedOperators)")
            }
        }

        // MARK: Tokens

        private mutating func tokenize() throws -> [Token] {
            var tokens: [Token] = []
            while index < characters.count {
                let character = characters[index]
                if character.isWhitespace {
                    index += 1
                    continue
                }
                var negated = false
                if character == "-", index + 1 < characters.count, !characters[index + 1].isWhitespace {
                    negated = true
                    index += 1
                }
                let next = characters[index]
                switch next {
                case "\"":
                    let phrase = quoted()
                    if !phrase.isEmpty { tokens.append(.phrase(phrase, negated: negated)) }
                case "(", "{":
                    index += 1
                    tokens.append(.open(negated: negated))
                case ")", "}":
                    index += 1
                    tokens.append(.close)
                default:
                    let word = bareWord()
                    if word == "OR" || word == "|" {
                        tokens.append(.or)
                    } else if word == "AND" {
                        continue
                    } else if word == "AROUND" {
                        if strict {
                            throw MailMCPError.invalidInput("AROUND isn't supported by local search; use a phrase in quotes or separate words.")
                        }
                        tokens.append(.word(word, negated: negated))
                    } else if let colon = word.firstIndex(of: ":"),
                              case let name = word[..<colon].lowercased(),
                              MailQuery.operatorNames.contains(name) {
                        let rest = String(word[word.index(after: colon)...])
                        let values = rest.isEmpty ? operatorValues() : [rest]
                        if !values.isEmpty {
                            tokens.append(.op(name: name, values: values, negated: negated))
                        }
                    } else if !word.isEmpty {
                        tokens.append(.word(word, negated: negated))
                    }
                }
            }
            return tokens
        }

        /// A word up to whitespace, a quote or a bracket.
        private mutating func bareWord() -> String {
            var word = ""
            while index < characters.count {
                let character = characters[index]
                if character.isWhitespace || "\"(){}".contains(character) { break }
                word.append(character)
                index += 1
            }
            if word.isEmpty, index < characters.count {
                word.append(characters[index])
                index += 1
            }
            return word
        }

        private mutating func quoted() -> String {
            index += 1
            var phrase = ""
            while index < characters.count, characters[index] != "\"" {
                phrase.append(characters[index])
                index += 1
            }
            index += 1
            return phrase.trimmingCharacters(in: .whitespaces)
        }

        /// The value after `name:` written with a space, in quotes, or as a group of alternatives.
        private mutating func operatorValues() -> [String] {
            while index < characters.count, characters[index].isWhitespace { index += 1 }
            guard index < characters.count else { return [] }
            switch characters[index] {
            case "\"":
                let value = quoted()
                return value.isEmpty ? [] : [value]
            case "(", "{":
                index += 1
                var values: [String] = []
                while index < characters.count {
                    let character = characters[index]
                    if character == ")" || character == "}" {
                        index += 1
                        break
                    }
                    if character.isWhitespace {
                        index += 1
                    } else if character == "\"" {
                        let value = quoted()
                        if !value.isEmpty { values.append(value) }
                    } else {
                        let word = bareWord()
                        if word != "OR", word != "|", word != "AND", !word.isEmpty { values.append(word) }
                    }
                }
                return values
            case ")", "}":
                return []
            default:
                let word = bareWord()
                return word.isEmpty ? [] : [word]
            }
        }
    }

    // MARK: - Values

    static func bytes(_ raw: String) -> Int64? {
        var text = raw.lowercased()
        if text.hasSuffix("b") { text.removeLast() }
        var multiplier: Int64 = 1
        switch text.last {
        case "k": multiplier = 1024
        case "m": multiplier = 1024 * 1024
        case "g": multiplier = 1024 * 1024 * 1024
        default: break
        }
        if multiplier > 1 { text.removeLast() }
        guard let number = Double(text), number >= 0 else { return nil }
        return Int64(number * Double(multiplier))
    }

    static func date(_ raw: String) -> Date? {
        if let seconds = Double(raw), raw.count >= 9, !raw.contains("-"), !raw.contains("/") {
            return Date(timeIntervalSince1970: seconds)
        }
        return MailSearchQuery.parseDate(raw)
    }

    /// `older_than:` / `newer_than:` ages: hours, days, weeks, months or years before `now`.
    static func ago(_ raw: String, now: Date = Date()) -> Date? {
        guard let unit = raw.last, let count = Int(raw.dropLast()), count >= 0 else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        switch unit {
        case "h": return now.addingTimeInterval(-Double(count) * 3600)
        case "d": return calendar.date(byAdding: .day, value: -count, to: now)
        case "w": return calendar.date(byAdding: .day, value: -7 * count, to: now)
        case "m": return calendar.date(byAdding: .month, value: -count, to: now)
        case "y": return calendar.date(byAdding: .year, value: -count, to: now)
        default: return nil
        }
    }

    /// Gmail writes label names in lowercase with spaces and slashes as hyphens; folder names are compared that way.
    static func labelForm(_ name: String) -> String {
        var result = ""
        for character in name {
            if character.isASCII, character.isUppercase {
                result += character.lowercased()
            } else if " /._".contains(character) {
                result.append("-")
            } else {
                result.append(character)
            }
        }
        return result
    }

    /// The SQL counterpart of `labelForm` (SQLite's LOWER only folds ASCII, as `labelForm` does).
    static func labelFormSQL(_ column: String) -> String {
        "REPLACE(REPLACE(REPLACE(REPLACE(LOWER(\(column)), ' ', '-'), '/', '-'), '.', '-'), '_', '-')"
    }

    /// Folder kinds a `label:` or `in:` value names.
    static func labelKind(_ value: String) -> MailboxKind? {
        switch labelForm(value) {
        case "inbox": return .inbox
        case "sent", "sent-mail", "sent-items", "sent-messages": return .sent
        case "draft", "drafts": return .drafts
        case "trash", "bin", "deleted", "deleted-items", "deleted-messages": return .trash
        case "spam", "junk", "junk-email", "junk-e-mail": return .spam
        case "all", "allmail", "all-mail": return .all
        case "archive", "archives": return .archive
        default: return nil
        }
    }
}

/// CJK text has no spaces between words, so the search index would take a whole run as one token. Spacing out
/// each CJK character (in indexed text and in queries alike) makes a query word match as a phrase of characters.
enum SearchSegmenter {
    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isCJK)
    }

    static func segmented(_ text: String) -> String {
        guard containsCJK(text) else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isCJK(scalar) {
                result.append(" ")
                result.append(scalar)
                result.append(" ")
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
