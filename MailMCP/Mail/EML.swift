import Foundation

/// The envelope fields read from a message header block.
struct EMLEnvelope: Sendable, Equatable {
    var subject: String = ""
    var from: String = ""
    var to: [String] = []
    var cc: [String] = []
    var bcc: [String] = []
    var date: Date?
    var messageID: String?
    var inReplyTo: String?
    var references: [String] = []
    var contentType: String = ""

    /// Same rule as the IMAP provider: first reference, else In-Reply-To, else the message's own id.
    var threadKey: String? { references.first ?? inReplyTo ?? messageID }
}

/// Builds the three stored forms of a message from what the server sent.
enum EML {
    static let storedLevelHeader = "X-MailMCP-Stored"
    static let originalContentTypeHeader = "X-MailMCP-Original-Content-Type"
    static let omittedPartHeader = "X-MailMCP-Omitted"

    /// The header block including the blank line that ends it. Bytes are kept as the server sent them.
    static func headerBlock(of raw: Data) -> Data {
        let bytes = [UInt8](raw)
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x0A {
                if index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    return Data(bytes[0...(index + 1)])
                }
                if index + 2 < bytes.count, bytes[index + 1] == 0x0D, bytes[index + 2] == 0x0A {
                    return Data(bytes[0...(index + 2)])
                }
            }
            index += 1
        }
        var whole = raw
        if !whole.isEmpty, whole.last != 0x0A { whole.append(contentsOf: [0x0D, 0x0A]) }
        whole.append(contentsOf: [0x0D, 0x0A])
        return whole
    }

    /// A Headers only `.eml`: the complete header block and no body.
    static func headersOnly(_ raw: Data) -> Data {
        headerBlock(of: raw)
    }

    /// An "Everything except attachments" `.eml`: original headers, decoded text and HTML, attachment placeholders.
    static func textOnly(headerBlock: Data, text: String, html: String?, omitted: [MailAttachmentMeta]) -> Data {
        let boundary = "mailmcp-\(UUID().uuidString)"
        var lines = headerLines(headerBlock)
        let originalType = removeHeaders(["content-type", "content-transfer-encoding", storedLevelHeader.lowercased()], from: &lines)
            .first { $0.name == "content-type" }?.value
        if !lines.contains(where: { $0.lowercased().hasPrefix("mime-version:") }) {
            lines.append("MIME-Version: 1.0")
        }
        if let originalType, !originalType.lowercased().hasPrefix("multipart/mixed; boundary=\"mailmcp-") {
            lines.append("\(originalContentTypeHeader): \(originalType)")
        }
        lines.append("\(storedLevelHeader): text; v=2")
        lines.append("Content-Type: multipart/mixed; boundary=\"\(boundary)\"")

        var out = lines.joined(separator: "\r\n") + "\r\n\r\n"
        let hasText = !text.isEmpty
        if hasText && html != nil {
            let inner = "mailmcp-alt-\(UUID().uuidString)"
            out += "--\(boundary)\r\nContent-Type: multipart/alternative; boundary=\"\(inner)\"\r\n\r\n"
            out += textPart(text, subtype: "plain", boundary: inner)
            out += textPart(html ?? "", subtype: "html", boundary: inner)
            out += "--\(inner)--\r\n"
        } else if let html {
            out += textPart(html, subtype: "html", boundary: boundary)
        } else {
            out += textPart(text, subtype: "plain", boundary: boundary)
        }
        for meta in omitted {
            let name = headerSafe(meta.filename)
            out += "--\(boundary)\r\n"
            out += "Content-Type: \(meta.mimeType); name=\"\(name)\"\r\n"
            out += "Content-Disposition: attachment; filename=\"\(name)\"\r\n"
            out += "\(omittedPartHeader): size=\(meta.size ?? 0); id=\(meta.id)\r\n\r\n"
        }
        out += "--\(boundary)--\r\n"
        var data = Data()
        data.append(wireData(out))
        return data
    }

    /// Re-stores a fuller `.eml` at a lower level without asking the server again.
    static func downgrade(_ raw: Data, to level: EMLLevel) -> Data {
        switch level {
        case .headers:
            return headersOnly(raw)
        case .text:
            if storedLevel(raw) == .text { return raw }
            let parsed = MIMEParser.parse(raw: raw)
            return textOnly(headerBlock: headerBlock(of: raw), text: parsed.text, html: parsed.html, omitted: parsed.attachments)
        case .full:
            return raw
        }
    }

    /// The level a stored `.eml` holds, judged from its own markers.
    static func storedLevel(_ data: Data) -> EMLLevel {
        let header = headerBlock(of: data)
        if header.count >= data.count - 2 { return .headers }
        let lines = headerLines(header)
        if lines.contains(where: { $0.lowercased().hasPrefix(storedLevelHeader.lowercased() + ":") }) { return .text }
        return .full
    }

    static func envelope(of raw: Data) -> EMLEnvelope {
        let headers = RFC822.parseHeaders(wireString(headerBlock(of: raw)))
        func decoded(_ name: String) -> String? {
            headers[name].map { MIMEParser.decodeEncodedWords($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        func list(_ name: String) -> [String] {
            RFC822.addressList(headers[name]).map(MIMEParser.decodeEncodedWords)
        }
        return EMLEnvelope(
            subject: decoded("subject") ?? "",
            from: decoded("from") ?? "",
            to: list("to"),
            cc: list("cc"),
            bcc: list("bcc"),
            date: RFC822.date(from: headers["date"]),
            messageID: RFC822.firstMessageID(headers["message-id"]),
            inReplyTo: RFC822.firstMessageID(headers["in-reply-to"]),
            references: RFC822.messageIDs(headers["references"]),
            contentType: headers[originalContentTypeHeader.lowercased()] ?? headers["content-type"] ?? ""
        )
    }

    /// A header block rebuilt from parsed fields, for messages a provider returned without their source.
    static func synthesizedHeaderBlock(from: String, to: [String], cc: [String], subject: String, date: Date?, messageID: String?) -> Data {
        var lines: [String] = []
        lines.append("From: \(encodedHeaderValue(from))")
        if !to.isEmpty { lines.append("To: \(to.map(encodedHeaderValue).joined(separator: ", "))") }
        if !cc.isEmpty { lines.append("Cc: \(cc.map(encodedHeaderValue).joined(separator: ", "))") }
        lines.append("Subject: \(encodedHeaderValue(subject))")
        if let date {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
            lines.append("Date: \(formatter.string(from: date))")
        }
        if let messageID, !messageID.isEmpty { lines.append("Message-ID: \(messageID)") }
        lines.append("X-MailMCP-Synthesized: yes")
        return wireData(lines.joined(separator: "\r\n") + "\r\n\r\n")
    }

    private static func encodedHeaderValue(_ value: String) -> String {
        let flat = value.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        guard flat.unicodeScalars.contains(where: { $0.value > 126 }) else { return flat }
        return "=?UTF-8?B?\(Data(flat.utf8).base64EncodedString())?="
    }

    // MARK: - Helpers

    private static func textPart(_ content: String, subtype: String, boundary: String) -> String {
        "--\(boundary)\r\nContent-Type: text/\(subtype); charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n"
            + quotedPrintable(content) + "\r\n"
    }

    /// Header block as unfolded-preserving raw lines (continuations stay attached to their field).
    private static func headerLines(_ block: Data) -> [String] {
        let text = wireString(block).replacingOccurrences(of: "\r\n", with: "\n")
        var fields: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.first == " " || line.first == "\t", let last = fields.popLast() {
                fields.append(last + "\r\n" + line)
            } else {
                fields.append(String(line))
            }
        }
        return fields
    }

    private static func removeHeaders(_ names: Set<String>, from lines: inout [String]) -> [(name: String, value: String)] {
        var removed: [(String, String)] = []
        lines.removeAll { field in
            guard let colon = field.firstIndex(of: ":") else { return false }
            let name = field[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard names.contains(name) else { return false }
            let value = field[field.index(after: colon)...]
                .replacingOccurrences(of: "\r\n", with: "")
                .trimmingCharacters(in: .whitespaces)
            removed.append((name, value))
            return true
        }
        return removed
    }

    private static func headerSafe(_ value: String) -> String {
        let cleaned = value.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        guard cleaned.unicodeScalars.contains(where: { $0.value > 126 }) else { return cleaned }
        return "=?UTF-8?B?\(Data(cleaned.utf8).base64EncodedString())?="
    }

    static func quotedPrintable(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var output = ""
        output.reserveCapacity(normalized.utf8.count + normalized.utf8.count / 8)
        let hex = Array("0123456789ABCDEF")
        for (lineIndex, line) in normalized.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if lineIndex > 0 { output += "\r\n" }
            let bytes = Array(line.utf8)
            var lineLength = 0
            for (index, byte) in bytes.enumerated() {
                let isLast = index == bytes.count - 1
                var token: String
                if (byte >= 33 && byte <= 126 && byte != 61) || ((byte == 32 || byte == 9) && !isLast) {
                    token = String(UnicodeScalar(byte))
                } else {
                    token = "=" + String(hex[Int(byte >> 4)]) + String(hex[Int(byte & 0x0F)])
                }
                if lineLength + token.count > 75 {
                    output += "=\r\n"
                    lineLength = 0
                }
                output += token
                lineLength += token.count
            }
        }
        return output
    }

    private static func wireString(_ data: Data) -> String {
        String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    private static func wireData(_ wire: String) -> Data {
        Data(wire.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) })
    }
}
