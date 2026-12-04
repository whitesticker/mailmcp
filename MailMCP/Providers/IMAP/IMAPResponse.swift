import Foundation

/// One untagged IMAP response as read off the wire: text runs with the literals (`{n}` payloads) that followed them.
struct IMAPResponseLine: Sendable {
    enum Segment: Sendable {
        case text(String)
        case literal(Data)
    }

    var segments: [Segment]

    var firstText: String {
        if case .text(let text) = segments.first { return text }
        return ""
    }
}

indirect enum IMAPValue: Sendable, Equatable {
    case atom(String)
    case string(Data)
    case list([IMAPValue])
    case nilValue

    var text: String? {
        switch self {
        case .atom(let value): return value
        case .string(let data): return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        case .list, .nilValue: return nil
        }
    }

    var data: Data? {
        switch self {
        case .string(let data): return data
        case .atom(let value): return Data(value.utf8)
        case .list, .nilValue: return nil
        }
    }

    var items: [IMAPValue] {
        if case .list(let values) = self { return values }
        return []
    }

    var isList: Bool {
        if case .list = self { return true }
        return false
    }
}

/// Parses IMAP response syntax: atoms, quoted strings, literals, NIL and parenthesized lists.
struct IMAPValueParser {
    private let segments: [IMAPResponseLine.Segment]
    private var segmentIndex = 0
    private var characters: [Character] = []
    private var charIndex = 0

    init(_ line: IMAPResponseLine) {
        segments = line.segments
        loadSegment()
    }

    init(text: String) {
        self.init(IMAPResponseLine(segments: [.text(text)]))
    }

    /// Every value until the end of the response.
    mutating func parseAll() -> [IMAPValue] {
        var values: [IMAPValue] = []
        while let value = parseValue() {
            values.append(value)
        }
        return values
    }

    mutating func parseValue() -> IMAPValue? {
        skipSpaces()
        if atLiteral {
            return takeLiteral()
        }
        guard let character = peek() else { return nil }
        switch character {
        case "(":
            advance()
            var values: [IMAPValue] = []
            while true {
                skipSpaces()
                if peek() == ")" {
                    advance()
                    break
                }
                guard let value = parseValue() else { break }
                values.append(value)
            }
            return .list(values)
        case ")":
            return nil
        case "\"":
            advance()
            var bytes = Data()
            while let current = peek() {
                advance()
                if current == "\\", let escaped = peek() {
                    advance()
                    bytes.append(contentsOf: Array(String(escaped).utf8))
                } else if current == "\"" {
                    break
                } else {
                    bytes.append(contentsOf: Array(String(current).utf8))
                }
            }
            return .string(bytes)
        default:
            var atom = ""
            var bracketDepth = 0
            while let current = peek() {
                if bracketDepth == 0 && (current == " " || current == "(" || current == ")") {
                    break
                }
                if current == "[" { bracketDepth += 1 }
                if current == "]" { bracketDepth = max(bracketDepth - 1, 0) }
                atom.append(current)
                advance()
            }
            if atom.uppercased() == "NIL" { return .nilValue }
            if atom.isEmpty { return nil }
            return .atom(atom)
        }
    }

    private var atLiteral: Bool {
        guard charIndex >= characters.count, segmentIndex < segments.count else { return false }
        if case .literal = segments[segmentIndex] { return true }
        return false
    }

    private mutating func takeLiteral() -> IMAPValue? {
        guard case .literal(let data) = segments[segmentIndex] else { return nil }
        segmentIndex += 1
        loadSegment()
        return .string(data)
    }

    private mutating func loadSegment() {
        characters = []
        charIndex = 0
        guard segmentIndex < segments.count, case .text(var text) = segments[segmentIndex] else { return }
        if segmentIndex + 1 < segments.count, case .literal = segments[segmentIndex + 1],
           let open = text.lastIndex(of: "{"), text.hasSuffix("}") {
            text = String(text[..<open])
        }
        characters = Array(text)
        segmentIndex += 1
    }

    private func peek() -> Character? {
        charIndex < characters.count ? characters[charIndex] : nil
    }

    private mutating func advance() {
        charIndex += 1
        if charIndex >= characters.count, !atLiteral, segmentIndex < segments.count {
            loadSegment()
        }
    }

    private mutating func skipSpaces() {
        while true {
            if let current = peek(), current == " " {
                advance()
                continue
            }
            if charIndex >= characters.count, segmentIndex < segments.count, !atLiteral {
                loadSegment()
                continue
            }
            return
        }
    }
}

/// The attributes of one `* n FETCH (...)` response that the mirror uses.
struct IMAPFetchRecord: Sendable {
    var sequence: Int = 0
    var uid: UInt32 = 0
    var flags: [String] = []
    var size: Int?
    var modSeq: UInt64?
    var internalDate: String?
    var gmailMessageID: String?
    var gmailThreadID: String?
    var gmailLabels: [String] = []
    var bodyStructure: IMAPValue?
    /// Section payloads keyed by the section text inside `BODY[...]`, e.g. "HEADER", "" (whole message), "1.2".
    var sections: [String: Data] = [:]

    static func parse(_ line: IMAPResponseLine) -> IMAPFetchRecord? {
        var parser = IMAPValueParser(line)
        let values = parser.parseAll()
        guard values.count >= 4, values[0].text == "*",
              let sequence = values[1].text.flatMap(Int.init),
              values[2].text?.uppercased() == "FETCH" else { return nil }
        var record = IMAPFetchRecord(sequence: sequence)
        let pairs = values[3].items
        var index = 0
        while index + 1 < pairs.count {
            let key = pairs[index].text?.uppercased() ?? ""
            let value = pairs[index + 1]
            index += 2
            switch key {
            case "UID":
                record.uid = value.text.flatMap { UInt32($0) } ?? 0
            case "FLAGS":
                record.flags = value.items.compactMap(\.text)
            case "RFC822.SIZE":
                record.size = value.text.flatMap { Int($0) }
            case "MODSEQ":
                record.modSeq = value.items.first?.text.flatMap { UInt64($0) }
            case "INTERNALDATE":
                record.internalDate = value.text
            case "X-GM-MSGID":
                record.gmailMessageID = value.text
            case "X-GM-THRID":
                record.gmailThreadID = value.text
            case "X-GM-LABELS":
                record.gmailLabels = value.items.compactMap(\.text)
            case "BODYSTRUCTURE", "BODY" where value.isList:
                record.bodyStructure = value
            default:
                if key.hasPrefix("BODY[") || key.hasPrefix("BINARY[") {
                    let open = key.firstIndex(of: "[")!
                    let close = key.lastIndex(of: "]") ?? key.endIndex
                    let section = String(key[key.index(after: open)..<close])
                    record.sections[section] = value.data ?? Data()
                }
            }
        }
        return record
    }
}

/// A leaf of a BODYSTRUCTURE tree with its IMAP section number.
struct IMAPBodyPart: Sendable, Equatable {
    var section: String
    var type: String
    var subtype: String
    var parameters: [String: String]
    var encoding: String
    /// Encoded size in octets, as the server reports it.
    var size: Int
    var disposition: String?
    var dispositionParameters: [String: String]

    var mimeType: String { "\(type)/\(subtype)" }

    var filename: String? {
        let raw = dispositionParameters["filename"] ?? parameters["name"]
        return raw.map(MIMEParser.decodeEncodedWords)
    }

    var isAttachment: Bool {
        if disposition?.lowercased() == "attachment" { return true }
        if filename != nil { return true }
        return !(type == "text" && (subtype == "plain" || subtype == "html"))
    }

    /// Roughly what the attachment occupies once transfer encoding is removed.
    var decodedSize: Int {
        encoding.lowercased() == "base64" ? size * 3 / 4 : size
    }

    static func leaves(of structure: IMAPValue) -> [IMAPBodyPart] {
        var result: [IMAPBodyPart] = []
        collect(structure, path: [], into: &result)
        return result
    }

    private static func collect(_ node: IMAPValue, path: [Int], into result: inout [IMAPBodyPart]) {
        let items = node.items
        guard !items.isEmpty else { return }
        if items[0].isList {
            var childIndex = 0
            for child in items where child.isList {
                childIndex += 1
                collect(child, path: path + [childIndex], into: &result)
            }
            return
        }
        let type = items[0].text?.lowercased() ?? "application"
        let subtype = items.count > 1 ? items[1].text?.lowercased() ?? "octet-stream" : "octet-stream"
        let parameters = items.count > 2 ? pairs(items[2]) : [:]
        let encoding = items.count > 5 ? items[5].text?.lowercased() ?? "7bit" : "7bit"
        let size = items.count > 6 ? items[6].text.flatMap { Int($0) } ?? 0 : 0
        let dispositionIndex: Int
        if type == "text" {
            dispositionIndex = 9
        } else if type == "message" && subtype == "rfc822" {
            dispositionIndex = 11
        } else {
            dispositionIndex = 8
        }
        var disposition: String?
        var dispositionParameters: [String: String] = [:]
        if items.count > dispositionIndex {
            let field = items[dispositionIndex].items
            disposition = field.first?.text
            if field.count > 1 { dispositionParameters = pairs(field[1]) }
        }
        result.append(IMAPBodyPart(
            section: path.isEmpty ? "1" : path.map(String.init).joined(separator: "."),
            type: type,
            subtype: subtype,
            parameters: parameters,
            encoding: encoding,
            size: size,
            disposition: disposition,
            dispositionParameters: dispositionParameters
        ))
    }

    private static func pairs(_ value: IMAPValue) -> [String: String] {
        let items = value.items
        var map: [String: String] = [:]
        var index = 0
        while index + 1 < items.count {
            if let key = items[index].text?.lowercased(), let value = items[index + 1].text {
                map[key.hasSuffix("*") ? String(key.dropLast()) : key] = value
            }
            index += 2
        }
        return map
    }
}
