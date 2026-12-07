import Foundation

enum RFC822 {
    static func parseHeaders(_ raw: String) -> [String: String] {
        var unfolded: [String] = []
        for line in raw.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            if line.first?.isWhitespace == true, let last = unfolded.popLast() {
                unfolded.append(last + " " + line.trimmingCharacters(in: .whitespaces))
            } else {
                unfolded.append(String(line))
            }
        }
        var headers: [String: String] = [:]
        for line in unfolded {
            guard let idx = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<idx]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            if let existing = headers[name], !existing.isEmpty {
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }
        return headers
    }

    static func date(from value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        var cleaned = value.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let formats = [
            "EEE, d MMM yyyy HH:mm:ss Z",
            "d MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm Z",
            "d MMM yyyy HH:mm Z",
            "EEE, d MMM yyyy HH:mm:ss zzz",
            "d MMM yyyy HH:mm:ss zzz",
            "EEE, d MMM yy HH:mm:ss Z",
            // IMAP INTERNALDATE, e.g. "17-Jul-1996 02:44:25 -0700"
            "d-MMM-yyyy HH:mm:ss Z"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: cleaned) {
                return date
            }
        }
        return nil
    }

    /// Splits an address list on commas outside quotes, angle brackets and comments.
    static func addressList(_ value: String?) -> [String] {
        guard let value, !value.isEmpty else { return [] }
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var angleDepth = 0
        var commentDepth = 0
        var previous: Character?
        for character in value {
            switch character {
            case "\"" where previous != "\\": inQuotes.toggle()
            case "<" where !inQuotes: angleDepth += 1
            case ">" where !inQuotes: angleDepth = max(angleDepth - 1, 0)
            case "(" where !inQuotes: commentDepth += 1
            case ")" where !inQuotes: commentDepth = max(commentDepth - 1, 0)
            default: break
            }
            if character == ",", !inQuotes, angleDepth == 0, commentDepth == 0 {
                result.append(current)
                current = ""
            } else {
                current.append(character)
            }
            previous = character
        }
        result.append(current)
        return result.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// The first `<...>` token of a Message-ID, In-Reply-To or References value.
    static func firstMessageID(_ value: String?) -> String? {
        messageIDs(value).first
    }

    static func messageIDs(_ value: String?) -> [String] {
        guard let value else { return [] }
        var ids: [String] = []
        var cursor = value.startIndex
        while let open = value[cursor...].firstIndex(of: "<"),
              let close = value[open...].firstIndex(of: ">") {
            ids.append(String(value[open...close]))
            cursor = value.index(after: close)
        }
        return ids
    }

    static func makeMessage(
        from: String,
        to: [String],
        cc: [String] = [],
        bcc: [String] = [],
        subject: String,
        body: String,
        extraHeaders: [String: String] = [:]
    ) -> String {
        var lines = [
            "From: \(from)",
            "To: \(to.joined(separator: ", "))"
        ]
        if !cc.isEmpty { lines.append("Cc: \(cc.joined(separator: ", "))") }
        if !bcc.isEmpty { lines.append("Bcc: \(bcc.joined(separator: ", "))") }
        for (key, value) in extraHeaders where !value.isEmpty {
            lines.append("\(key): \(value)")
        }
        lines.append("Subject: \(subject)")
        lines.append("Date: \(rfc2822Now())")
        lines.append("MIME-Version: 1.0")
        lines.append("Content-Type: text/plain; charset=utf-8")
        lines.append("Content-Transfer-Encoding: 8bit")
        lines.append("")
        lines.append(body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n"))
        if !body.hasSuffix("\n") {
            lines.append("")
        }
        return lines.joined(separator: "\r\n")
    }

    static func rfc2822Now() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: Date())
    }

    static func splitMessage(_ raw: String) -> (headers: [String: String], body: String) {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if let range = normalized.range(of: "\n\n") {
            return (parseHeaders(String(normalized[..<range.lowerBound])), String(normalized[range.upperBound...]))
        }
        return (parseHeaders(normalized), "")
    }

    static func addresses(_ value: String?) -> [String] {
        guard let value, !value.isEmpty else { return [] }
        return value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

/// Parses MIME bodies on a Latin-1 "wire" string (one character per byte) so transfer encodings and charsets decode losslessly.
enum MIMEParser {
    typealias Parsed = (text: String, html: String?, attachments: [MailAttachmentMeta])

    private struct Collector {
        var text = ""
        var html: String?
        var attachments: [MailAttachmentMeta] = []
        /// Attachment ids whose bytes were left out of the stored file (placeholders).
        var omitted: Set<String> = []
    }

    private static let omittedHeaderKey = EML.omittedPartHeader.lowercased()

    /// Ids of attachments a stored file holds only as placeholders.
    static func omittedAttachmentIDs(raw: Data) -> Set<String> {
        guard raw.range(of: Data(EML.omittedPartHeader.utf8)) != nil else { return [] }
        let split = splitHeadersAndBody(normalizedWireString(raw), trimLeading: false)
        var collector = Collector()
        walk(headers: split.headers, body: split.body, section: [], into: &collector)
        return collector.omitted
    }

    /// The message with the leaves at `sections` (as in "imap:2.1" without the prefix) reduced to placeholders like
    /// those of "Everything except attachments"; every other part and the structure stay. Nil when none was there.
    static func omitting(raw: Data, sections: Set<String>) -> Data? {
        var count = 0
        let rebuilt = omit(entity: normalizedWireString(raw), path: [], targets: sections, count: &count)
        guard count > 0 else { return nil }
        return wireBytes(rebuilt.replacingOccurrences(of: "\n", with: "\r\n"))
    }

    private static func omit(entity: String, path: [Int], targets: Set<String>, count: inout Int) -> String {
        let headerText: String
        let body: String
        if entity.hasPrefix("\n") {
            headerText = ""
            body = String(entity.dropFirst())
        } else if let range = entity.range(of: "\n\n") {
            headerText = String(entity[..<range.lowerBound])
            body = String(entity[range.upperBound...])
        } else {
            return entity
        }
        let headers = RFC822.parseHeaders(headerText)
        var contentType = headers["content-type"] ?? ""
        let declared = mediaType(contentType)
        if declared.isEmpty || declared == "text/plain", let inferred = inferredMultipartType(from: body) {
            contentType = inferred
        }
        if mediaType(contentType).hasPrefix("multipart/"), let boundary = boundary(from: contentType) {
            let before = count
            let parts = multipartBodies(body, boundary: boundary).enumerated().map { offset, part -> String in
                let leading = part.prefix { $0 == "\n" }
                return String(leading) + omit(entity: String(part.dropFirst(leading.count)), path: path + [offset + 1], targets: targets, count: &count)
            }
            guard count > before else { return entity }
            let delimiter = "--" + boundary
            return headerText + "\n\n" + parts.map { delimiter + "\n" + $0 + "\n" }.joined() + delimiter + "--\n"
        }
        let sectionID = path.isEmpty ? "1" : path.map(String.init).joined(separator: ".")
        guard targets.contains(sectionID), headers[omittedHeaderKey] == nil else { return entity }
        let encoding = headers["content-transfer-encoding"]?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let size = transferDecoded(body, encoding: encoding).count
        count += 1
        return headerText + "\n\(EML.omittedPartHeader): size=\(size); id=imap:\(sectionID)\n\n"
    }

    static func parse(raw: Data) -> Parsed {
        let wire = normalizedWireString(raw)
        let split = splitHeadersAndBody(wire, trimLeading: false)
        var parsed = parse(headers: split.headers, wireBody: split.body)
        // Repair `.eml` files saved before quoted-printable CRLF soft line breaks were stripped in `decodePart`.
        if let stored = split.headers[EML.storedLevelHeader.lowercased()]?.trimmingCharacters(in: .whitespaces).lowercased(),
           stored == "text" {
            if let html = parsed.html {
                parsed.html = repairLegacySoftBreaks(html)
            }
            parsed.text = repairLegacySoftBreaks(parsed.text)
        }
        return parsed
    }

    /// Removes literal `=\n` soft line breaks left behind by an earlier `decodePart` bug in legacy `X-MailMCP-Stored: text` files.
    static func repairLegacySoftBreaks(_ input: String) -> String {
        guard input.contains("=\n") || input.contains("= \n") || input.contains("=\t\n") else { return input }
        // Strip `=[ \t]*\n` when not immediately followed by a quote (to avoid touching rare wrapped HTML attributes like `href=\n"`).
        var result = ""
        result.reserveCapacity(input.count)
        var i = input.startIndex
        while i < input.endIndex {
            if input[i] == "=" {
                var j = input.index(after: i)
                while j < input.endIndex && (input[j] == " " || input[j] == "\t") {
                    j = input.index(after: j)
                }
                if j < input.endIndex && input[j] == "\n" {
                    let afterNL = input.index(after: j)
                    let nextChar = afterNL < input.endIndex ? input[afterNL] : nil
                    if nextChar != "\"" && nextChar != "'" {
                        i = afterNL
                        continue
                    }
                }
            }
            result.append(input[i])
            i = input.index(after: i)
        }
        return result
    }

    static func plainText(from headers: [String: String], body: String) -> Parsed {
        parse(headers: headers, wireBody: normalizeLineEndings(wireString(Data(body.utf8))))
    }

    /// Text of one fetched MIME part: transfer encoding removed, then the charset decoded.
    static func decodePart(_ data: Data, encoding: String, charset: String?) -> String {
        decodeText(transferDecoded(normalizedWireString(data), encoding: encoding.lowercased()), charset: charset)
    }

    /// The decoded bytes of the leaf at IMAP `section` (as in attachment ids "imap:2.1"), with its metadata.
    static func partData(raw: Data, section: String) -> (meta: MailAttachmentMeta, data: Data)? {
        let wire = normalizedWireString(raw)
        let split = splitHeadersAndBody(wire, trimLeading: false)
        return findPart(headers: split.headers, body: split.body, path: [], target: section)
    }

    private static func findPart(headers: [String: String], body: String, path: [Int], target: String) -> (meta: MailAttachmentMeta, data: Data)? {
        var contentType = headers["content-type"] ?? ""
        let declared = mediaType(contentType)
        if declared.isEmpty || declared == "text/plain", let inferred = inferredMultipartType(from: body) {
            contentType = inferred
        }
        let type = mediaType(contentType).isEmpty ? "text/plain" : mediaType(contentType)
        if type.hasPrefix("multipart/"), let boundary = boundary(from: contentType) {
            for (offset, part) in multipartBodies(body, boundary: boundary).enumerated() {
                let split = splitHeadersAndBody(part, trimLeading: true)
                if let found = findPart(headers: split.headers, body: split.body, path: path + [offset + 1], target: target) {
                    return found
                }
            }
            return nil
        }
        let sectionID = path.isEmpty ? "1" : path.map(String.init).joined(separator: ".")
        guard sectionID == target, headers[omittedHeaderKey] == nil else { return nil }
        let disposition = headers["content-disposition"] ?? ""
        let filename = parameter("filename", in: disposition) ?? parameter("name", in: contentType)
        let encoding = headers["content-transfer-encoding"]?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let data = transferDecoded(body, encoding: encoding)
        let meta = MailAttachmentMeta(
            id: "imap:\(sectionID)",
            filename: filename.map(decodeEncodedWords) ?? "attachment-\(sectionID)",
            mimeType: type,
            size: data.count
        )
        return (meta, data)
    }

    private static func parse(headers: [String: String], wireBody: String) -> Parsed {
        var collector = Collector()
        walk(headers: headers, body: wireBody, section: [], into: &collector)
        var text = collector.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty, let html = collector.html {
            text = MailText.plainText(fromHTML: html)
        }
        return (text, collector.html, collector.attachments)
    }

    private static func walk(headers: [String: String], body: String, section: [Int], into collector: inout Collector) {
        var contentType = headers["content-type"] ?? ""
        let declared = mediaType(contentType)
        if declared.isEmpty || declared == "text/plain", let inferred = inferredMultipartType(from: body) {
            contentType = inferred
        }
        let type = mediaType(contentType).isEmpty ? "text/plain" : mediaType(contentType)

        if type.hasPrefix("multipart/"), let boundary = boundary(from: contentType) {
            for (offset, part) in multipartBodies(body, boundary: boundary).enumerated() {
                let split = splitHeadersAndBody(part, trimLeading: true)
                walk(headers: split.headers, body: split.body, section: section + [offset + 1], into: &collector)
            }
            return
        }

        let disposition = headers["content-disposition"] ?? ""
        let filename = parameter("filename", in: disposition) ?? parameter("name", in: contentType)
        let encoding = headers["content-transfer-encoding"]?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let isText = type == "text/plain" || type == "text/html"
        if !isText || filename != nil || disposition.lowercased().hasPrefix("attachment") {
            let sectionID = section.isEmpty ? "1" : section.map(String.init).joined(separator: ".")
            let encodedSize = body.utf8.count
            var size = encoding == "base64" ? encodedSize * 3 / 4 : encodedSize
            if let placeholder = headers[omittedHeaderKey] {
                collector.omitted.insert("imap:\(sectionID)")
                size = parameter("size", in: "omitted; " + placeholder).flatMap(Int.init) ?? 0
            }
            collector.attachments.append(
                MailAttachmentMeta(
                    id: "imap:\(sectionID)",
                    filename: filename.map(decodeEncodedWords) ?? "attachment-\(sectionID)",
                    mimeType: type,
                    size: size
                )
            )
            return
        }

        let decoded = decodeText(transferDecoded(body, encoding: encoding), charset: parameter("charset", in: contentType))
        if type == "text/html" {
            if collector.html == nil { collector.html = decoded }
        } else if collector.text.isEmpty {
            collector.text = decoded
        }
    }

    private static func wireString(_ data: Data) -> String {
        String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    private static func wireBytes(_ wire: String) -> Data {
        wire.data(using: .isoLatin1) ?? Data(wire.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) })
    }

    private static func normalizeLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// `normalizeLineEndings(wireString(raw))`, done on the bytes: messages run to tens of megabytes.
    private static func normalizedWireString(_ raw: Data) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(raw.count)
        raw.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            var index = 0
            while index < input.count {
                let byte = input[index]
                if byte == 13 {
                    bytes.append(10)
                    if index + 1 < input.count, input[index + 1] == 10 { index += 1 }
                } else {
                    bytes.append(byte)
                }
                index += 1
            }
        }
        return wireString(Data(bytes))
    }

    private static func mediaType(_ contentType: String) -> String {
        contentType.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
    }

    private static func transferDecoded(_ wire: String, encoding: String) -> Data {
        switch encoding {
        case "quoted-printable":
            return quotedPrintableDecoded(wireBytes(wire))
        case "base64":
            var compact = [UInt8]()
            compact.reserveCapacity(wire.utf8.count)
            for byte in wire.utf8 where byte != 32 && byte != 9 && byte != 10 && byte != 13 {
                compact.append(byte)
            }
            if compact.count % 4 != 0 {
                compact.append(contentsOf: [UInt8](repeating: UInt8(ascii: "="), count: 4 - compact.count % 4))
            }
            return Data(base64Encoded: Data(compact), options: .ignoreUnknownCharacters) ?? wireBytes(wire)
        default:
            return wireBytes(wire)
        }
    }

    static func quotedPrintableDecoded(_ bytes: Data) -> Data {
        let input = [UInt8](bytes)
        var output = Data(capacity: input.count)
        var index = 0
        func hexValue(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: return byte - 48
            case 65...70: return byte - 55
            case 97...102: return byte - 87
            default: return nil
            }
        }
        while index < input.count {
            let byte = input[index]
            guard byte == UInt8(ascii: "=") else {
                output.append(byte)
                index += 1
                continue
            }
            var lookahead = index + 1
            while lookahead < input.count, input[lookahead] == UInt8(ascii: " ") || input[lookahead] == UInt8(ascii: "\t") {
                lookahead += 1
            }
            if lookahead < input.count, input[lookahead] == UInt8(ascii: "\r") {
                index = lookahead + 1
                if index < input.count, input[index] == UInt8(ascii: "\n") {
                    index += 1
                }
            } else if lookahead < input.count, input[lookahead] == UInt8(ascii: "\n") {
                index = lookahead + 1
            } else if lookahead >= input.count {
                index = lookahead
            } else if index + 2 < input.count, let high = hexValue(input[index + 1]), let low = hexValue(input[index + 2]) {
                output.append(high << 4 | low)
                index += 3
            } else {
                output.append(byte)
                index += 1
            }
        }
        return output
    }

    private static func decodeText(_ data: Data, charset: String?) -> String {
        if let charset, let encoding = stringEncoding(charset), let text = String(data: data, encoding: encoding) {
            return text
        }
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    private static func stringEncoding(_ charset: String) -> String.Encoding? {
        let name = charset.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")).lowercased()
        guard !name.isEmpty else { return nil }
        if name == "utf-8" || name == "utf8" || name == "us-ascii" { return .utf8 }
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
    }

    /// Decodes RFC 2047 words such as `=?UTF-8?B?...?=` in filenames and header values.
    static func decodeEncodedWords(_ wireValue: String) -> String {
        let value = decodeText(wireBytes(wireValue), charset: nil)
            .replacingOccurrences(of: #"\?=\s+=\?"#, with: "?==?", options: .regularExpression)
        guard value.contains("=?"),
              let regex = try? NSRegularExpression(pattern: #"=\?([^?]+)\?([bBqQ])\?([^?]*)\?="#) else { return value }
        var result = ""
        var cursor = value.startIndex
        for match in regex.matches(in: value, range: NSRange(value.startIndex..., in: value)) {
            guard let whole = Range(match.range, in: value),
                  let charsetRange = Range(match.range(at: 1), in: value),
                  let modeRange = Range(match.range(at: 2), in: value),
                  let textRange = Range(match.range(at: 3), in: value) else { continue }
            let payload = String(value[textRange])
            let bytes: Data
            if value[modeRange].lowercased() == "b" {
                bytes = transferDecoded(payload, encoding: "base64")
            } else {
                bytes = quotedPrintableDecoded(Data(payload.replacingOccurrences(of: "_", with: " ").utf8))
            }
            result += value[cursor..<whole.lowerBound]
            result += decodeText(bytes, charset: String(value[charsetRange]))
            cursor = whole.upperBound
        }
        result += value[cursor...]
        return result
    }

    private static func parameter(_ name: String, in header: String) -> String? {
        for piece in header.split(separator: ";").dropFirst() {
            let pair = piece.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            if key == name || key == name + "*" {
                let value = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    private static func multipartBodies(_ body: String, boundary: String) -> [String] {
        // Parts are sliced out of `body` between delimiter lines rather than split into lines and rejoined:
        // an encoded attachment can be hundreds of thousands of lines.
        let delimiter = "--" + boundary
        let utf8 = body.utf8
        var parts: [String] = []
        var inside = false
        // Where the current part's first line starts; nil while the delimiter line was the body's last line.
        var partStart: String.Index?
        func part(endingBefore lineStart: String.Index) -> String {
            guard let partStart, partStart < lineStart else { return "" }
            return String(body[partStart..<utf8.index(before: lineStart)])
        }
        var lineStart = utf8.startIndex
        while true {
            let lineEnd = utf8[lineStart...].firstIndex(of: 10) ?? utf8.endIndex
            // Only a line starting with "-" or blank space (0xC2 leads a no-break space) can be a delimiter.
            if let first = utf8[lineStart..<lineEnd].first,
               first == UInt8(ascii: "-") || first == 32 || first == 9 || first == 0xC2 {
                let trimmed = body[lineStart..<lineEnd].trimmingCharacters(in: .whitespaces)
                if trimmed == delimiter + "--" {
                    if inside { parts.append(part(endingBefore: lineStart)) }
                    return parts
                }
                if trimmed == delimiter {
                    if inside { parts.append(part(endingBefore: lineStart)) }
                    inside = true
                    partStart = lineEnd == utf8.endIndex ? nil : utf8.index(after: lineEnd)
                }
            }
            guard lineEnd < utf8.endIndex else { break }
            lineStart = utf8.index(after: lineEnd)
        }
        if inside, let partStart { parts.append(String(body[partStart...])) }
        return parts
    }

    private static func inferredMultipartType(from body: String) -> String? {
        guard body.drop(while: { $0.isWhitespace }).hasPrefix("--") else { return nil }
        let normalized = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("--") else { return nil }
        guard trimmed.range(of: "Content-Type:", options: .caseInsensitive) != nil else { return nil }
        let first = trimmed.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        let token = first.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !token.hasPrefix("--") else { return nil }
        return "multipart/mixed; boundary=\(token)"
    }

    private static func splitHeadersAndBody(_ part: String, trimLeading: Bool) -> (headers: [String: String], body: String) {
        let normalized = trimLeading ? String(part.drop { $0 == "\n" }) : part
        if normalized.hasPrefix("\n") {
            return ([:], String(normalized.dropFirst()))
        }
        if let range = normalized.range(of: "\n\n") {
            let headerText = String(normalized[..<range.lowerBound])
            let body = String(normalized[range.upperBound...])
            return (RFC822.parseHeaders(headerText), body)
        }
        if normalized.range(of: #"^[A-Za-z-]+:"#, options: .regularExpression) != nil {
            return (RFC822.parseHeaders(normalized), "")
        }
        return ([:], normalized)
    }

    private static func boundary(from contentType: String) -> String? {
        let pattern = "boundary="
        guard let range = contentType.range(of: pattern, options: .caseInsensitive) else { return nil }
        var value = String(contentType[range.upperBound...])
        if let semi = value.firstIndex(of: ";") {
            value = String(value[..<semi])
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
    }
}
