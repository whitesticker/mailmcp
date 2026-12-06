import Foundation

// MARK: - Public Export Models (UI-agnostic)

enum MailboxExportPackaging: String, CaseIterable, Identifiable, Sendable {
    case zip
    case folder

    var id: String { rawValue }

    var title: String {
        switch self {
        case .zip: return "Single .zip archive"
        case .folder: return "Plain folder"
        }
    }

    var summary: String {
        switch self {
        case .zip:
            return "One unencrypted .zip file. Easier to move, back up, or copy when exporting thousands of messages."
        case .folder:
            return "Unencrypted folder at the destination. Open .eml files or index.html right away without unzipping."
        }
    }
}

struct MailboxExportOptions: Equatable, Sendable {
    var includeEML = true
    var includeMbox = false
    var includeJSONL = true
    var includeHTML = false
    var packaging: MailboxExportPackaging = .zip

    var hasAnyOutput: Bool {
        includeEML || includeMbox || includeJSONL || includeHTML
    }

    var selectedTitles: [String] {
        var titles: [String] = []
        if includeEML { titles.append(".eml folder") }
        if includeMbox { titles.append("mbox") }
        if includeJSONL { titles.append("JSON Lines") }
        if includeHTML { titles.append("HTML archive") }
        return titles
    }
}

struct MailboxExportSnapshot: Equatable, Sendable {
    var accountEmail: String
    var syncOptionTitle: String
    var lastSyncedAt: Date?
    var isSyncing: Bool
    var syncProgressText: String?
    var totalMessages: Int
    var fullCount: Int
    var textOnlyCount: Int
    var headersOnlyCount: Int
    var emlBytes: Int64

    var coverageSummary: String {
        var parts: [String] = []
        if fullCount > 0 { parts.append("\(fullCount.formatted()) complete") }
        if textOnlyCount > 0 { parts.append("\(textOnlyCount.formatted()) text only") }
        if headersOnlyCount > 0 { parts.append("\(headersOnlyCount.formatted()) headers only") }
        if parts.isEmpty { return "No stored messages yet" }
        return "\(totalMessages.formatted()) stored (\(parts.joined(separator: ", ")))"
    }

    var diskSizeText: String {
        ByteCountFormatter.string(fromByteCount: emlBytes, countStyle: .file)
    }
}

enum MailboxExportStatus: Equatable, Sendable {
    case idle
    case exporting(progress: Double, stage: String, detail: String)
    case completed(outputURL: URL, exportedCount: Int, totalBytes: Int64, includedSummary: String)
    case failed(String)

    var isRunning: Bool {
        if case .exporting = self { return true }
        return false
    }
}

struct ExportAttachmentInfo: Codable, Equatable, Sendable {
    var partID: String
    var filename: String
    var mimeType: String
    var size: Int64
    var stored: Bool
}

struct ExportMessageRecord: Equatable, Sendable {
    var contentKey: String
    var messageID: String
    var rfcMessageID: String?
    var threadID: String?
    var primaryFolder: String
    var folders: [String]
    var labels: [String]
    var from: String
    var to: [String]
    var cc: [String]
    var bcc: [String]
    var subject: String
    var date: Date?
    var snippet: String
    var isUnread: Bool
    var isStarred: Bool
    var level: EMLLevel
    var emlPath: String
    var emlBytes: Int64
    var attachments: [ExportAttachmentInfo]
}

struct MailboxExportMetadata: Sendable {
    var accountID: UUID
    var accountEmail: String
    var providerTitle: String
    var isGmail: Bool
    var syncOptionTitle: String
    var exportedAt: Date
    var lastSyncedAt: Date?
}

struct MailboxExportResult: Equatable, Sendable {
    var outputURL: URL
    var exportedCount: Int
    var skippedCount: Int
    var totalBytes: Int64
    var includedSummary: String
}

enum MailboxExportError: LocalizedError, Sendable {
    case noFormatsSelected
    case noStoredMessages
    case archiveFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .noFormatsSelected:
            return "Select at least one format or metadata option to export."
        case .noStoredMessages:
            return "There are no locally stored messages to export for this mailbox."
        case .archiveFailed(let detail):
            return "Could not create .zip archive: \(detail)"
        case .cancelled:
            return "Export was cancelled."
        }
    }
}

// MARK: - Decoupling Protocols

/// Read-only source of deduplicated stored messages for export.
protocol MailboxExportSource: Sendable {
    func totalExportableCount(accountID: UUID) -> Int
    func fetchExportBatch(accountID: UUID, afterContentKey: String?, limit: Int) -> [ExportMessageRecord]
    func readRawEML(relativePath: String) -> Data?
}

/// Platform-replaceable archiver for `.zip` packaging.
protocol ExportArchiver: Sendable {
    func archiveDirectory(_ sourceDirectory: URL, to destinationZip: URL) throws
}

struct DittoZipArchiver: ExportArchiver {
    func archiveDirectory(_ sourceDirectory: URL, to destinationZip: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationZip.path) {
            try fm.removeItem(at: destinationZip)
        }
        try fm.createDirectory(at: destinationZip.deletingLastPathComponent(), withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", sourceDirectory.path, destinationZip.path]
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()

        if process.terminationStatus != 0 {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw MailboxExportError.archiveFailed(text.isEmpty ? "ditto exited with status \(process.terminationStatus)" : text)
        }
    }
}

/// Cross-reference paths produced by primary message sinks for metadata/HTML sinks.
struct ExportWrittenRefs: Sendable {
    var emlRelativePath: String?
    var mboxRelativePath: String?
}

struct ExportSummaryCounts: Sendable {
    var totalMessages: Int
    var skippedMessages: Int
    var fullCount: Int
    var textOnlyCount: Int
    var headersOnlyCount: Int
    var folderCounts: [String: Int]
}

/// Pluggable output writer for a single export format.
protocol MailboxExportSink: AnyObject {
    func write(record: ExportMessageRecord, rawEML: Data, annotatedEML: Data, refs: ExportWrittenRefs) throws -> ExportWrittenRefs
    func finish(metadata: MailboxExportMetadata, counts: ExportSummaryCounts) throws
    func close()
}

// MARK: - Folder Ranking & Path Helpers

enum ExportFolderHelper {
    /// Lower rank wins as the primary folder for a deduplicated message.
    static func folderRank(name: String, kind: String?) -> Int {
        let resolved = kind.flatMap(MailboxKind.init(rawValue:)) ?? MailboxMatcher.kind(ofName: name)
        switch resolved {
        case .inbox: return 0
        case .other: return 1
        case .sent: return 2
        case .drafts: return 3
        case .archive: return 4
        case .all: return 5
        case .trash: return 6
        case .spam: return 7
        }
    }

    static func primaryFolder(from memberships: [(name: String, kind: String?)]) -> String {
        let nonEmpty = memberships.filter { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let best = nonEmpty.min(by: { lhs, rhs in
            let lr = folderRank(name: lhs.name, kind: lhs.kind)
            let rr = folderRank(name: rhs.name, kind: rhs.kind)
            if lr != rr { return lr < rr }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }) else {
            return "Unfiled"
        }
        return best.name
    }

    /// Converts a folder name (possibly nested like `Work/Receipts` or `[Gmail]/All Mail`) into safe path segments.
    static func safeFolderSegments(_ folder: String) -> [String] {
        let cleaned = folder
            .split(separator: "/")
            .map { sanitizeComponent(String($0), maxLength: 60) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        return cleaned.isEmpty ? ["Unfiled"] : cleaned
    }

    static func safeFlatName(_ folder: String) -> String {
        safeFolderSegments(folder).joined(separator: " - ")
    }

    static func sanitizeComponent(_ raw: String, maxLength: Int) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
            .union(.controlCharacters)
            .union(.newlines)
        var out = ""
        out.reserveCapacity(min(raw.count, maxLength))
        var prevSpace = false
        for scalar in raw.unicodeScalars {
            if invalid.contains(scalar) || CharacterSet.whitespaces.contains(scalar) {
                if !out.isEmpty && !prevSpace {
                    out.append(" ")
                    prevSpace = true
                }
            } else {
                out.unicodeScalars.append(scalar)
                prevSpace = false
            }
            if out.count >= maxLength + 16 { break }
        }
        var collapsed = out.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if collapsed.count > maxLength {
            collapsed = String(collapsed.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return collapsed
    }

    static func senderDisplayName(_ from: String) -> String {
        let trimmed = from.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lt = trimmed.firstIndex(of: "<") {
            let name = trimmed[..<lt]
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
            if !name.isEmpty { return name }
            let after = trimmed[trimmed.index(after: lt)...]
            if let gt = after.firstIndex(of: ">") {
                return String(after[..<gt])
            }
        }
        return trimmed.isEmpty ? "Unknown" : trimmed
    }

    private static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    static func emlFilename(date: Date?, from: String, subject: String) -> String {
        let datePart: String
        if let date {
            let comps = utcCalendar.dateComponents([.year, .month, .day], from: date)
            datePart = String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
        } else {
            datePart = "0000-00-00"
        }
        let sender = sanitizeComponent(senderDisplayName(from), maxLength: 36)
        let subj = sanitizeComponent(subject.isEmpty ? "(no subject)" : subject, maxLength: 64)
        let base = "\(datePart) \(sender.isEmpty ? "Unknown" : sender) – \(subj.isEmpty ? "(no subject)" : subj)"
        return base
    }

    static func yearSegment(for date: Date?) -> String {
        guard let date else { return "Undated" }
        let year = utcCalendar.component(.year, from: date)
        return String(format: "%04d", year)
    }

    static func slug(for text: String) -> String {
        let lower = text.lowercased()
        let allowed = CharacterSet.alphanumerics
        var out = ""
        var prevDash = false
        for scalar in lower.unicodeScalars {
            if allowed.contains(scalar) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "folder" : String(trimmed.prefix(48))
    }
}

// MARK: - Header Injection (X-Gmail-Labels / X-MailMCP-Folders)

enum EMLHeaderInjector {
    static func annotate(_ rawEML: Data, folders: [String], labels: [String], isGmail: Bool) -> Data {
        let headerName = isGmail ? "X-Gmail-Labels" : "X-MailMCP-Folders"
        let values = mergedValues(folders: folders, labels: labels, isGmail: isGmail)
        guard !values.isEmpty else { return rawEML }

        let headerValue = encodeHeaderValue(values.joined(separator: ","))
        let injectedLine = "\(headerName): \(headerValue)\r\n"

        var output = Data(capacity: injectedLine.utf8.count + rawEML.count)
        output.append(Data(injectedLine.utf8))
        output.append(rawEML)
        return output
    }

    private static func mergedValues(folders: [String], labels: [String], isGmail: Bool) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        let candidates = isGmail ? (folders + labels) : folders
        for item in candidates {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // Skip IMAP system flags such as \Seen or \Flagged when emitting folder/label names.
            if trimmed.hasPrefix("\\") { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed.replacingOccurrences(of: ",", with: " "))
            }
        }
        return result
    }

    private static func encodeHeaderValue(_ value: String) -> String {
        let flat = value.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        guard flat.unicodeScalars.contains(where: { $0.value > 126 }) else { return flat }
        return "=?UTF-8?B?\(Data(flat.utf8).base64EncodedString())?="
    }
}

// MARK: - Format Sinks

final class EMLFolderSink: MailboxExportSink {
    private let rootDir: URL
    private let fm = FileManager.default
    private var usedNamesByDir: [String: Set<String>] = [:]

    init(stagingRoot: URL) throws {
        self.rootDir = stagingRoot.appendingPathComponent("eml", isDirectory: true)
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
    }

    func write(record: ExportMessageRecord, rawEML: Data, annotatedEML: Data, refs: ExportWrittenRefs) throws -> ExportWrittenRefs {
        let segments = ExportFolderHelper.safeFolderSegments(record.primaryFolder) + [ExportFolderHelper.yearSegment(for: record.date)]
        var dir = rootDir
        for seg in segments {
            dir = dir.appendingPathComponent(seg, isDirectory: true)
        }
        let dirKey = segments.joined(separator: "/")
        if usedNamesByDir[dirKey] == nil {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            usedNamesByDir[dirKey] = []
        }

        let base = ExportFolderHelper.emlFilename(date: record.date, from: record.from, subject: record.subject)
        var candidate = "\(base).eml"
        var suffix = 2
        while usedNamesByDir[dirKey]?.contains(candidate.lowercased()) == true {
            candidate = "\(base) (\(suffix)).eml"
            suffix += 1
        }
        usedNamesByDir[dirKey]?.insert(candidate.lowercased())

        let fileURL = dir.appendingPathComponent(candidate)
        try annotatedEML.write(to: fileURL)

        var updated = refs
        updated.emlRelativePath = (["eml"] + segments + [candidate]).joined(separator: "/")
        return updated
    }

    func finish(metadata: MailboxExportMetadata, counts: ExportSummaryCounts) throws {}
    func close() {}
}

final class MboxSink: MailboxExportSink {
    private let rootDir: URL
    private let fm = FileManager.default
    private let maxOpenHandles = 32
    private var handles: [String: FileHandle] = [:]
    private var lruOrder: [String] = []
    private var filenameByFolder: [String: String] = [:]
    private var usedFilenames: Set<String> = []

    private let ctimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE MMM dd HH:mm:ss yyyy"
        return f
    }()

    init(stagingRoot: URL) throws {
        self.rootDir = stagingRoot.appendingPathComponent("mbox", isDirectory: true)
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
    }

    func write(record: ExportMessageRecord, rawEML: Data, annotatedEML: Data, refs: ExportWrittenRefs) throws -> ExportWrittenRefs {
        let filename = mboxFilename(for: record.primaryFolder)
        let handle = try openHandle(for: filename)

        let envelopeSender = Self.envelopeAddress(from: record.from)
        let stamp = ctimeFormatter.string(from: record.date ?? Date(timeIntervalSince1970: 0))
        let fromLine = "From \(envelopeSender) \(stamp)\n"
        try handle.write(contentsOf: Data(fromLine.utf8))

        let escaped = Self.escapeMboxrd(annotatedEML)
        try handle.write(contentsOf: escaped)

        if escaped.last != 0x0A {
            try handle.write(contentsOf: Data([0x0A]))
        }
        try handle.write(contentsOf: Data([0x0A]))

        var updated = refs
        updated.mboxRelativePath = "mbox/\(filename)"
        return updated
    }

    func finish(metadata: MailboxExportMetadata, counts: ExportSummaryCounts) throws {
        close()
    }

    func close() {
        for handle in handles.values {
            try? handle.close()
        }
        handles.removeAll()
        lruOrder.removeAll()
    }

    private func mboxFilename(for folder: String) -> String {
        if let existing = filenameByFolder[folder] { return existing }
        let base = ExportFolderHelper.safeFlatName(folder)
        var candidate = "\(base).mbox"
        var n = 2
        while usedFilenames.contains(candidate.lowercased()) {
            candidate = "\(base) (\(n)).mbox"
            n += 1
        }
        usedFilenames.insert(candidate.lowercased())
        filenameByFolder[folder] = candidate
        return candidate
    }

    private func openHandle(for filename: String) throws -> FileHandle {
        if let existing = handles[filename] {
            lruOrder.removeAll { $0 == filename }
            lruOrder.append(filename)
            return existing
        }
        if handles.count >= maxOpenHandles, let evicted = lruOrder.first {
            lruOrder.removeFirst()
            if let old = handles.removeValue(forKey: evicted) {
                try? old.close()
            }
        }
        let url = rootDir.appendingPathComponent(filename)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        handles[filename] = handle
        lruOrder.append(filename)
        return handle
    }

    static func envelopeAddress(from raw: String) -> String {
        if let lt = raw.firstIndex(of: "<"), let gt = raw[lt...].firstIndex(of: ">") {
            let addr = raw[raw.index(after: lt)..<gt].trimmingCharacters(in: .whitespacesAndNewlines)
            if !addr.isEmpty, !addr.contains(" ") { return addr }
        }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.contains("@"), !cleaned.contains(" ") { return cleaned }
        return "MAILER-DAEMON"
    }

    /// Escapes lines matching `^*From ` per mboxrd (`>From `, `>>From `, etc.) and normalizes CRLF -> LF.
    static func escapeMboxrd(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var output = Data()
        output.reserveCapacity(bytes.count + bytes.count / 64)

        var i = 0
        var atLineStart = true
        while i < bytes.count {
            if atLineStart {
                // Check for zero or more '>' followed by "From "
                var j = i
                while j < bytes.count && bytes[j] == 0x3E { // '>'
                    j += 1
                }
                if j + 5 <= bytes.count,
                   bytes[j] == 0x46,     // 'F'
                   bytes[j + 1] == 0x72, // 'r'
                   bytes[j + 2] == 0x6F, // 'o'
                   bytes[j + 3] == 0x6D, // 'm'
                   bytes[j + 4] == 0x20  // ' '
                {
                    output.append(0x3E) // prepend '>'
                }
                atLineStart = false
            }

            let b = bytes[i]
            if b == 0x0D, i + 1 < bytes.count, bytes[i + 1] == 0x0A {
                output.append(0x0A)
                i += 2
                atLineStart = true
            } else if b == 0x0A {
                output.append(0x0A)
                i += 1
                atLineStart = true
            } else {
                output.append(b)
                i += 1
            }
        }
        return output
    }
}

final class JSONLMetadataSink: MailboxExportSink {
    private struct MessageLine: Encodable {
        var contentKey: String
        var messageID: String
        var rfcMessageID: String?
        var threadID: String?
        var primaryFolder: String
        var folders: [String]
        var labels: [String]
        var from: String
        var to: [String]
        var cc: [String]
        var bcc: [String]
        var subject: String
        var date: Date?
        var isUnread: Bool
        var isStarred: Bool
        var storedLevel: String
        var emlPath: String?
        var mboxFile: String?
        var attachments: [ExportAttachmentInfo]
    }

    private struct SummaryFile: Encodable {
        var formatVersion: Int
        var accountEmail: String
        var provider: String
        var syncOption: String
        var exportedAt: Date
        var lastSyncedAt: Date?
        var totalMessages: Int
        var skippedMessages: Int
        var completeness: Completeness
        var folders: [String: Int]

        struct Completeness: Encodable {
            var complete: Int
            var textOnly: Int
            var headersOnly: Int
        }
    }

    private let stagingRoot: URL
    private var handle: FileHandle?
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    init(stagingRoot: URL) throws {
        self.stagingRoot = stagingRoot
        let jsonlURL = stagingRoot.appendingPathComponent("messages.jsonl")
        FileManager.default.createFile(atPath: jsonlURL.path, contents: nil)
        self.handle = try FileHandle(forWritingTo: jsonlURL)
    }

    func write(record: ExportMessageRecord, rawEML: Data, annotatedEML: Data, refs: ExportWrittenRefs) throws -> ExportWrittenRefs {
        guard let handle else { return refs }
        let line = MessageLine(
            contentKey: record.contentKey,
            messageID: record.messageID,
            rfcMessageID: record.rfcMessageID,
            threadID: record.threadID,
            primaryFolder: record.primaryFolder,
            folders: record.folders,
            labels: record.labels,
            from: record.from,
            to: record.to,
            cc: record.cc,
            bcc: record.bcc,
            subject: record.subject,
            date: record.date,
            isUnread: record.isUnread,
            isStarred: record.isStarred,
            storedLevel: Self.levelName(record.level),
            emlPath: refs.emlRelativePath,
            mboxFile: refs.mboxRelativePath,
            attachments: record.attachments
        )
        var data = try encoder.encode(line)
        data.append(0x0A)
        try handle.write(contentsOf: data)
        return refs
    }

    func finish(metadata: MailboxExportMetadata, counts: ExportSummaryCounts) throws {
        close()
        let summary = SummaryFile(
            formatVersion: 1,
            accountEmail: metadata.accountEmail,
            provider: metadata.providerTitle,
            syncOption: metadata.syncOptionTitle,
            exportedAt: metadata.exportedAt,
            lastSyncedAt: metadata.lastSyncedAt,
            totalMessages: counts.totalMessages,
            skippedMessages: counts.skippedMessages,
            completeness: .init(
                complete: counts.fullCount,
                textOnly: counts.textOnlyCount,
                headersOnly: counts.headersOnlyCount
            ),
            folders: counts.folderCounts
        )
        let pretty = JSONEncoder()
        pretty.dateEncodingStrategy = .iso8601
        pretty.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try pretty.encode(summary)
        try data.write(to: stagingRoot.appendingPathComponent("summary.json"))
    }

    func close() {
        try? handle?.close()
        handle = nil
    }

    private static func levelName(_ level: EMLLevel) -> String {
        switch level {
        case .headers: return "headers"
        case .text: return "text"
        case .full: return "full"
        }
    }
}

final class HTMLArchiveSink: MailboxExportSink {
    private struct IndexEntry {
        var pageRelativePath: String
        var primaryFolder: String
        var folders: [String]
        var from: String
        var to: String
        var subject: String
        var snippet: String
        var excerpt: String
        var attachmentNames: [String]
        var date: Date?
        var isUnread: Bool
        var isStarred: Bool
        var level: EMLLevel
        var attachmentCount: Int
    }

    private struct SearchIndexRecord: Encodable {
        var p: String
        var s: String
        var f: String
        var t: String?
        var d: String
        var m: [String]
        var x: String?
        var a: [String]?
        var u: Int?
        var k: Int?
    }

    private let htmlRoot: URL
    private let messagesDir: URL
    private let foldersDir: URL
    private let fm = FileManager.default
    private let pageSize = 100
    private var sequence = 0
    private var entries: [IndexEntry] = []

    /// Message & folder pages stay strictly script-free; remote images stay blocked everywhere.
    private static let cspMeta = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:;">"#
    /// Only index.html (which renders no untrusted message HTML) allows local search scripts.
    private static let indexCSPMeta = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'self' 'unsafe-inline'; img-src data:;">"#

    private static let sharedCSS = """
    :root { color-scheme: light dark; }
    body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; margin: 0; padding: 24px; line-height: 1.5; max-width: 960px; margin-inline: auto; color: CanvasText; background: Canvas; }
    a { color: LinkText; text-decoration: none; }
    a:hover { text-decoration: underline; }
    header { border-bottom: 1px solid rgba(128,128,128,0.28); padding-bottom: 12px; margin-bottom: 18px; }
    h1 { font-size: 20px; margin: 0 0 4px 0; }
    .muted { opacity: 0.7; font-size: 13px; }
    .pill { display: inline-block; padding: 2px 8px; border-radius: 999px; font-size: 12px; background: rgba(128,128,128,0.16); margin-right: 6px; }
    .list { list-style: none; padding: 0; margin: 0; }
    .row { border-bottom: 1px solid rgba(128,128,128,0.18); padding: 10px 4px; display: flex; justify-content: space-between; gap: 16px; }
    .row-main { min-width: 0; flex: 1; }
    .row-subject { font-weight: 500; }
    .unread .row-subject { font-weight: 700; }
    .row-date { font-size: 12px; opacity: 0.7; white-space: nowrap; }
    .meta-table { width: 100%; border-collapse: collapse; margin-bottom: 16px; font-size: 13px; }
    .meta-table th { text-align: left; width: 96px; opacity: 0.7; padding: 3px 8px 3px 0; vertical-align: top; }
    .meta-table td { padding: 3px 0; word-break: break-word; }
    .notice { padding: 10px 12px; border-radius: 8px; background: rgba(128,128,128,0.12); font-size: 13px; margin: 12px 0; }
    .body-box { border: 1px solid rgba(128,128,128,0.24); border-radius: 8px; padding: 16px; overflow-x: auto; }
    pre.plain { white-space: pre-wrap; word-wrap: break-word; font-family: inherit; margin: 0; }
    .pager { display: flex; gap: 12px; align-items: center; margin: 16px 0; font-size: 13px; }
    .folder-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(220px, 1fr)); gap: 10px; margin-top: 14px; }
    .folder-card { border: 1px solid rgba(128,128,128,0.24); border-radius: 8px; padding: 12px; display: flex; justify-content: space-between; align-items: center; }
    .search-box { border: 1px solid rgba(128,128,128,0.28); border-radius: 10px; padding: 12px; margin: 14px 0; background: rgba(128,128,128,0.06); }
    .search-row { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; }
    .search-input { flex: 1 1 260px; font: inherit; padding: 7px 10px; border-radius: 7px; border: 1px solid rgba(128,128,128,0.35); background: Canvas; color: CanvasText; }
    .search-select { font: inherit; font-size: 13px; padding: 6px 8px; border-radius: 7px; border: 1px solid rgba(128,128,128,0.35); background: Canvas; color: CanvasText; }
    .search-filters { display: flex; flex-wrap: wrap; gap: 12px; align-items: center; margin-top: 8px; font-size: 13px; }
    .search-filters label { display: inline-flex; align-items: center; gap: 5px; cursor: pointer; }
    .btn { font: inherit; font-size: 13px; padding: 5px 10px; border-radius: 7px; border: 1px solid rgba(128,128,128,0.35); background: Canvas; color: CanvasText; cursor: pointer; }
    .btn:disabled { opacity: 0.45; cursor: default; }
    .hidden { display: none; }
    """

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    init(stagingRoot: URL) throws {
        self.htmlRoot = stagingRoot.appendingPathComponent("html", isDirectory: true)
        self.messagesDir = htmlRoot.appendingPathComponent("messages", isDirectory: true)
        self.foldersDir = htmlRoot.appendingPathComponent("folders", isDirectory: true)
        try fm.createDirectory(at: messagesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: foldersDir, withIntermediateDirectories: true)
    }

    func write(record: ExportMessageRecord, rawEML: Data, annotatedEML: Data, refs: ExportWrittenRefs) throws -> ExportWrittenRefs {
        sequence += 1
        let shard = String(format: "%02d", sequence % 100)
        let shardDir = messagesDir.appendingPathComponent(shard, isDirectory: true)
        if !fm.fileExists(atPath: shardDir.path) {
            try fm.createDirectory(at: shardDir, withIntermediateDirectories: true)
        }
        let filename = String(format: "msg-%06d.html", sequence)
        let relPath = "messages/\(shard)/\(filename)"

        let bodyHTML: String
        let searchExcerpt: String
        if record.level == .headers {
            bodyHTML = #"<div class="notice">Only headers were stored locally for this message. Raise the mailbox sync option and sync again to include message bodies.</div>"#
            searchExcerpt = Self.cleanExcerpt(record.snippet, maxLength: 500)
        } else {
            let parsed = MIMEParser.parse(raw: rawEML)
            let plainForSearch: String
            if !parsed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                plainForSearch = parsed.text
            } else if let html = parsed.html {
                plainForSearch = Self.stripHTMLTags(html)
            } else {
                plainForSearch = record.snippet
            }
            searchExcerpt = Self.cleanExcerpt(plainForSearch, maxLength: 500)

            if let html = parsed.html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                bodyHTML = #"<div class="body-box">\#(Self.sanitizeHTMLBody(html))</div>"#
            } else if !parsed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                bodyHTML = #"<div class="body-box"><pre class="plain">\#(Self.escapeHTML(parsed.text))</pre></div>"#
            } else {
                bodyHTML = #"<div class="notice">(Empty message body)</div>"#
            }
        }

        let attachmentSection: String
        if record.attachments.isEmpty {
            attachmentSection = ""
        } else {
            let rows = record.attachments.map { att in
                let size = ByteCountFormatter.string(fromByteCount: att.size, countStyle: .file)
                let state = att.stored ? "Included in .eml" : "Not stored locally"
                return "<li>\(Self.escapeHTML(att.filename)) <span class=\"muted\">(\(Self.escapeHTML(att.mimeType)), \(size) · \(state))</span></li>"
            }.joined(separator: "\n")
            attachmentSection = "<h3>Attachments (\(record.attachments.count))</h3><ul>\(rows)</ul>"
        }

        let emlLink: String
        if let emlRel = refs.emlRelativePath {
            let encoded = emlRel.split(separator: "/").map {
                String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
            }.joined(separator: "/")
            emlLink = #"<p class="muted"><a href="../../../\#(encoded)">Open original .eml file</a></p>"#
        } else {
            emlLink = ""
        }

        let pills = record.folders.map { "<span class=\"pill\">\(Self.escapeHTML($0))</span>" }.joined()
        let dateText = record.date.map { dateFormatter.string(from: $0) } ?? "Unknown date"
        let subjectText = record.subject.isEmpty ? "(no subject)" : record.subject

        let html = """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        \(Self.cspMeta)
        <title>\(Self.escapeHTML(subjectText))</title>
        <style>\(Self.sharedCSS)</style>
        </head>
        <body>
        <header>
          <p class="muted"><a href="../../index.html">← All Folders</a></p>
          <h1>\(Self.escapeHTML(subjectText))</h1>
          <div>\(pills)</div>
        </header>
        <table class="meta-table">
          <tr><th>From</th><td>\(Self.escapeHTML(record.from))</td></tr>
          \(record.to.isEmpty ? "" : "<tr><th>To</th><td>\(Self.escapeHTML(record.to.joined(separator: ", ")))</td></tr>")
          \(record.cc.isEmpty ? "" : "<tr><th>Cc</th><td>\(Self.escapeHTML(record.cc.joined(separator: ", ")))</td></tr>")
          <tr><th>Date</th><td>\(Self.escapeHTML(dateText))</td></tr>
        </table>
        \(emlLink)
        \(bodyHTML)
        \(attachmentSection)
        </body>
        </html>
        """

        try Data(html.utf8).write(to: shardDir.appendingPathComponent(filename))

        let recipientsText = Self.cleanExcerpt((record.to + record.cc).joined(separator: ", "), maxLength: 240)
        entries.append(IndexEntry(
            pageRelativePath: relPath,
            primaryFolder: record.primaryFolder,
            folders: record.folders,
            from: record.from,
            to: recipientsText,
            subject: subjectText,
            snippet: record.snippet,
            excerpt: searchExcerpt,
            attachmentNames: record.attachments.map(\.filename),
            date: record.date,
            isUnread: record.isUnread,
            isStarred: record.isStarred,
            level: record.level,
            attachmentCount: record.attachments.count
        ))

        return refs
    }

    func finish(metadata: MailboxExportMetadata, counts: ExportSummaryCounts) throws {
        // Group entries by every folder they belong to so browsing any folder shows all of its messages.
        var byFolder: [String: [IndexEntry]] = [:]
        for entry in entries {
            let membership = entry.folders.isEmpty ? [entry.primaryFolder] : entry.folders
            for folder in membership {
                byFolder[folder, default: []].append(entry)
            }
        }

        let sortedFolders = byFolder.keys.sorted { lhs, rhs in
            let lr = ExportFolderHelper.folderRank(name: lhs, kind: nil)
            let rr = ExportFolderHelper.folderRank(name: rhs, kind: nil)
            if lr != rr { return lr < rr }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }

        var usedSlugs: Set<String> = []
        var folderCards: [String] = []

        for folder in sortedFolders {
            var slug = ExportFolderHelper.slug(for: folder)
            var n = 2
            while usedSlugs.contains(slug) {
                slug = "\(ExportFolderHelper.slug(for: folder))-\(n)"
                n += 1
            }
            usedSlugs.insert(slug)

            let items = (byFolder[folder] ?? []).sorted {
                ($0.date ?? .distantPast) > ($1.date ?? .distantPast)
            }
            let totalPages = max(1, (items.count + pageSize - 1) / pageSize)

            for page in 1...totalPages {
                let start = (page - 1) * pageSize
                let end = min(items.count, start + pageSize)
                let slice = items[start..<end]

                let rows = slice.map { entry in
                    let dateStr = entry.date.map { dateFormatter.string(from: $0) } ?? ""
                    let star = entry.isStarred ? "★ " : ""
                    let att = entry.attachmentCount > 0 ? " 📎\(entry.attachmentCount)" : ""
                    let snippet = entry.snippet.isEmpty ? "" : "<div class=\"muted\">\(Self.escapeHTML(String(entry.snippet.prefix(140))))</div>"
                    return """
                    <li class="row\(entry.isUnread ? " unread" : "")">
                      <div class="row-main">
                        <a class="row-subject" href="../\(entry.pageRelativePath)">\(star)\(Self.escapeHTML(entry.subject))</a>\(att)
                        <div class="muted">\(Self.escapeHTML(entry.from))</div>
                        \(snippet)
                      </div>
                      <div class="row-date">\(Self.escapeHTML(dateStr))</div>
                    </li>
                    """
                }.joined(separator: "\n")

                var pagerParts: [String] = []
                if page > 1 {
                    pagerParts.append("<a href=\"\(slug)-page-\(page - 1).html\">← Previous</a>")
                }
                pagerParts.append("<span class=\"muted\">Page \(page) of \(totalPages)</span>")
                if page < totalPages {
                    pagerParts.append("<a href=\"\(slug)-page-\(page + 1).html\">Next →</a>")
                }
                let pager = totalPages > 1 ? "<div class=\"pager\">\(pagerParts.joined(separator: " "))</div>" : ""

                let pageHTML = """
                <!DOCTYPE html>
                <html lang="en">
                <head>
                <meta charset="utf-8">
                \(Self.cspMeta)
                <title>\(Self.escapeHTML(folder)) — \(Self.escapeHTML(metadata.accountEmail))</title>
                <style>\(Self.sharedCSS)</style>
                </head>
                <body>
                <header>
                  <p class="muted"><a href="../index.html">← All Folders</a></p>
                  <h1>\(Self.escapeHTML(folder))</h1>
                  <div class="muted">\(items.count.formatted()) message\(items.count == 1 ? "" : "s")</div>
                </header>
                \(pager)
                <ul class="list">\(rows)</ul>
                \(pager)
                </body>
                </html>
                """
                try Data(pageHTML.utf8).write(to: foldersDir.appendingPathComponent("\(slug)-page-\(page).html"))
            }

            folderCards.append("""
            <a class="folder-card" href="folders/\(slug)-page-1.html">
              <span>\(Self.escapeHTML(folder))</span>
              <span class="muted">\(items.count.formatted())</span>
            </a>
            """)
        }

        // Write lightweight offline search index as JS so file:// works in every browser without CORS issues.
        let newestFirst = entries.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        let searchRecords: [SearchIndexRecord] = newestFirst.map { entry in
            SearchIndexRecord(
                p: entry.pageRelativePath,
                s: entry.subject,
                f: entry.from,
                t: entry.to.isEmpty ? nil : entry.to,
                d: entry.date.map { dateFormatter.string(from: $0) } ?? "",
                m: entry.folders.isEmpty ? [entry.primaryFolder] : entry.folders,
                x: entry.excerpt.isEmpty ? nil : entry.excerpt,
                a: entry.attachmentNames.isEmpty ? nil : entry.attachmentNames,
                u: entry.isUnread ? 1 : nil,
                k: entry.isStarred ? 1 : nil
            )
        }
        let jsonData = try JSONEncoder().encode(searchRecords)
        let jsonString = String(decoding: jsonData, as: UTF8.self)
            .replacingOccurrences(of: "</", with: "<\\/")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        let searchJS = "window.__MAILMCP_SEARCH_INDEX__ = \(jsonString);\n"
        try Data(searchJS.utf8).write(to: htmlRoot.appendingPathComponent("search-index.js"))

        let folderOptions = sortedFolders.map { folder in
            "<option value=\"\(Self.escapeHTML(folder))\">\(Self.escapeHTML(folder))</option>"
        }.joined(separator: "\n")

        let indexHTML = """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        \(Self.indexCSPMeta)
        <title>MailMCP Export — \(Self.escapeHTML(metadata.accountEmail))</title>
        <style>\(Self.sharedCSS)</style>
        </head>
        <body>
        <header>
          <h1>\(Self.escapeHTML(metadata.accountEmail))</h1>
          <div class="muted">Exported \(Self.escapeHTML(dateFormatter.string(from: metadata.exportedAt))) · \(counts.totalMessages.formatted()) messages · \(Self.escapeHTML(metadata.syncOptionTitle))</div>
        </header>
        <div class="notice">Offline read-only archive exported from MailMCP. Remote images and message scripts are blocked.</div>
        <section class="search-box" aria-label="Search exported mail">
          <div class="search-row">
            <input id="q" class="search-input" type="search" placeholder="Search subject, sender, recipient, attachment, or preview… (use &quot;phrase&quot; or -exclude)" autocomplete="off">
            <select id="folder-filter" class="search-select" aria-label="Filter by folder">
              <option value="">All folders</option>
              \(folderOptions)
            </select>
            <button id="clear-btn" class="btn hidden" type="button">Clear</button>
          </div>
          <div class="search-filters">
            <label><input id="only-unread" type="checkbox"> Unread</label>
            <label><input id="only-starred" type="checkbox"> Starred</label>
            <label><input id="only-att" type="checkbox"> Has attachment</label>
            <span id="search-status" class="muted"></span>
          </div>
        </section>
        <div id="search-results" class="hidden">
          <div id="pager-top" class="pager"></div>
          <ul id="results-list" class="list"></ul>
          <div id="pager-bottom" class="pager"></div>
        </div>
        <div id="folders-section" class="folder-grid">
          \(folderCards.joined(separator: "\n"))
        </div>
        <script src="search-index.js"></script>
        <script>
        (function () {
          var DATA = Array.isArray(window.__MAILMCP_SEARCH_INDEX__) ? window.__MAILMCP_SEARCH_INDEX__ : [];
          var PAGE_SIZE = 100;
          var qEl = document.getElementById('q');
          var folderEl = document.getElementById('folder-filter');
          var unreadEl = document.getElementById('only-unread');
          var starredEl = document.getElementById('only-starred');
          var attEl = document.getElementById('only-att');
          var clearBtn = document.getElementById('clear-btn');
          var statusEl = document.getElementById('search-status');
          var resultsBox = document.getElementById('search-results');
          var listEl = document.getElementById('results-list');
          var pagerTop = document.getElementById('pager-top');
          var pagerBottom = document.getElementById('pager-bottom');
          var foldersSection = document.getElementById('folders-section');

          var haystacks = DATA.map(function (item) {
            return [
              item.s || '',
              item.f || '',
              item.t || '',
              (item.m || []).join(' '),
              (item.a || []).join(' '),
              item.x || ''
            ].join('\\n').toLowerCase();
          });

          var currentMatches = [];
          var currentPage = 1;

          function parseQuery(raw) {
            var include = [];
            var exclude = [];
            var re = /(-?)(?:"([^"]+)"|(\\S+))/g;
            var match;
            while ((match = re.exec(raw)) !== null) {
              var neg = match[1] === '-';
              var term = (match[2] || match[3] || '').toLowerCase().trim();
              if (!term) continue;
              if (neg) exclude.push(term);
              else include.push(term);
            }
            return { include: include, exclude: exclude };
          }

          function renderPager(container, totalPages) {
            container.textContent = '';
            if (totalPages <= 1) return;
            var prev = document.createElement('button');
            prev.className = 'btn';
            prev.type = 'button';
            prev.textContent = '← Previous';
            prev.disabled = currentPage <= 1;
            prev.addEventListener('click', function () {
              currentPage -= 1;
              renderPage();
              window.scrollTo(0, 0);
            });
            var label = document.createElement('span');
            label.className = 'muted';
            label.textContent = 'Page ' + currentPage + ' of ' + totalPages;
            var next = document.createElement('button');
            next.className = 'btn';
            next.type = 'button';
            next.textContent = 'Next →';
            next.disabled = currentPage >= totalPages;
            next.addEventListener('click', function () {
              currentPage += 1;
              renderPage();
              window.scrollTo(0, 0);
            });
            container.appendChild(prev);
            container.appendChild(label);
            container.appendChild(next);
          }

          function renderPage() {
            listEl.textContent = '';
            var total = currentMatches.length;
            var totalPages = Math.max(1, Math.ceil(total / PAGE_SIZE));
            if (currentPage > totalPages) currentPage = totalPages;
            renderPager(pagerTop, totalPages);
            renderPager(pagerBottom, totalPages);

            if (total === 0) {
              var empty = document.createElement('li');
              empty.className = 'notice';
              empty.textContent = 'No matching messages.';
              listEl.appendChild(empty);
              return;
            }

            var start = (currentPage - 1) * PAGE_SIZE;
            var end = Math.min(total, start + PAGE_SIZE);
            var frag = document.createDocumentFragment();
            for (var i = start; i < end; i++) {
              var item = DATA[currentMatches[i]];
              var li = document.createElement('li');
              li.className = item.u ? 'row unread' : 'row';

              var main = document.createElement('div');
              main.className = 'row-main';

              var a = document.createElement('a');
              a.className = 'row-subject';
              a.href = item.p;
              a.textContent = (item.k ? '★ ' : '') + (item.s || '(no subject)');
              main.appendChild(a);

              if (item.a && item.a.length > 0) {
                var att = document.createElement('span');
                att.className = 'muted';
                att.textContent = ' 📎' + item.a.length;
                main.appendChild(att);
              }

              var meta = document.createElement('div');
              meta.className = 'muted';
              var folderTag = (item.m && item.m.length) ? ' · ' + item.m.join(', ') : '';
              meta.textContent = (item.f || '') + folderTag;
              main.appendChild(meta);

              if (item.x) {
                var preview = document.createElement('div');
                preview.className = 'muted';
                preview.textContent = item.x.slice(0, 160);
                main.appendChild(preview);
              }

              var dateDiv = document.createElement('div');
              dateDiv.className = 'row-date';
              dateDiv.textContent = item.d || '';

              li.appendChild(main);
              li.appendChild(dateDiv);
              frag.appendChild(li);
            }
            listEl.appendChild(frag);
          }

          function saveHash() {
            var params = new URLSearchParams();
            if (qEl.value.trim()) params.set('q', qEl.value.trim());
            if (folderEl.value) params.set('folder', folderEl.value);
            if (unreadEl.checked) params.set('unread', '1');
            if (starredEl.checked) params.set('starred', '1');
            if (attEl.checked) params.set('att', '1');
            var s = params.toString();
            try {
              history.replaceState(null, '', s ? '#' + s : location.pathname + location.search);
            } catch (_) {}
          }

          function runSearch() {
            var raw = qEl.value.trim();
            var folder = folderEl.value;
            var onlyUnread = unreadEl.checked;
            var onlyStarred = starredEl.checked;
            var onlyAtt = attEl.checked;
            var active = Boolean(raw || folder || onlyUnread || onlyStarred || onlyAtt);

            clearBtn.classList.toggle('hidden', !active);
            saveHash();

            if (!active) {
              statusEl.textContent = '';
              resultsBox.classList.add('hidden');
              foldersSection.classList.remove('hidden');
              return;
            }

            var parsed = parseQuery(raw);
            currentMatches = [];
            for (var i = 0; i < DATA.length; i++) {
              var item = DATA[i];
              if (folder && (!item.m || item.m.indexOf(folder) === -1)) continue;
              if (onlyUnread && !item.u) continue;
              if (onlyStarred && !item.k) continue;
              if (onlyAtt && (!item.a || item.a.length === 0)) continue;

              var text = haystacks[i];
              var ok = true;
              for (var j = 0; j < parsed.include.length; j++) {
                if (text.indexOf(parsed.include[j]) === -1) { ok = false; break; }
              }
              if (!ok) continue;
              for (var k = 0; k < parsed.exclude.length; k++) {
                if (text.indexOf(parsed.exclude[k]) !== -1) { ok = false; break; }
              }
              if (ok) currentMatches.push(i);
            }

            currentPage = 1;
            statusEl.textContent = currentMatches.length.toLocaleString() + ' match' + (currentMatches.length === 1 ? '' : 'es');
            foldersSection.classList.add('hidden');
            resultsBox.classList.remove('hidden');
            renderPage();
          }

          var debounce = null;
          qEl.addEventListener('input', function () {
            clearTimeout(debounce);
            debounce = setTimeout(runSearch, 120);
          });
          folderEl.addEventListener('change', runSearch);
          unreadEl.addEventListener('change', runSearch);
          starredEl.addEventListener('change', runSearch);
          attEl.addEventListener('change', runSearch);
          clearBtn.addEventListener('click', function () {
            qEl.value = '';
            folderEl.value = '';
            unreadEl.checked = false;
            starredEl.checked = false;
            attEl.checked = false;
            runSearch();
            qEl.focus();
          });

          if (location.hash && location.hash.length > 1) {
            var initParams = new URLSearchParams(location.hash.slice(1));
            qEl.value = initParams.get('q') || '';
            folderEl.value = initParams.get('folder') || '';
            unreadEl.checked = initParams.get('unread') === '1';
            starredEl.checked = initParams.get('starred') === '1';
            attEl.checked = initParams.get('att') === '1';
            runSearch();
          }
        })();
        </script>
        </body>
        </html>
        """
        try Data(indexHTML.utf8).write(to: htmlRoot.appendingPathComponent("index.html"))
    }

    func close() {}

    static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func cleanExcerpt(_ text: String, maxLength: Int) -> String {
        var out = ""
        out.reserveCapacity(min(text.count, maxLength))
        var prevSpace = false
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar) {
                if !out.isEmpty && !prevSpace {
                    out.append(" ")
                    prevSpace = true
                }
            } else {
                out.unicodeScalars.append(scalar)
                prevSpace = false
            }
            if out.count >= maxLength { break }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stripHTMLTags(_ html: String) -> String {
        var stripped = sanitizeHTMLBody(html)
        stripped = stripped.replacingOccurrences(of: #"(?is)<style\b[^>]*>.*?</style>"#, with: " ", options: .regularExpression)
        stripped = stripped.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        return stripped
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
    }

    /// Removes active script/iframe tags as defense-in-depth alongside the strict CSP meta header.
    static func sanitizeHTMLBody(_ html: String) -> String {
        var cleaned = html
        for pattern in [
            #"(?is)<script\b[^>]*>.*?</script>"#,
            #"(?is)<iframe\b[^>]*>.*?</iframe>"#,
            #"(?is)<object\b[^>]*>.*?</object>"#,
            #"(?is)<embed\b[^>]*>"#
        ] {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return cleaned
    }
}

// MARK: - Exporter Orchestrator

final class MailboxExporter: Sendable {
    private let source: any MailboxExportSource
    private let archiver: any ExportArchiver
    private let batchSize: Int

    init(
        source: any MailboxExportSource,
        archiver: any ExportArchiver = DittoZipArchiver(),
        batchSize: Int = 500
    ) {
        self.source = source
        self.archiver = archiver
        self.batchSize = max(1, batchSize)
    }

    func export(
        metadata: MailboxExportMetadata,
        options: MailboxExportOptions,
        destinationURL: URL,
        progress: @escaping @Sendable (Double, String, String) -> Void = { _, _, _ in }
    ) throws -> MailboxExportResult {
        guard options.hasAnyOutput else {
            throw MailboxExportError.noFormatsSelected
        }

        let expectedTotal = source.totalExportableCount(accountID: metadata.accountID)
        guard expectedTotal > 0 else {
            throw MailboxExportError.noStoredMessages
        }

        let fm = FileManager.default
        let stagingParent = fm.temporaryDirectory.appendingPathComponent("mailmcp-export-\(UUID().uuidString)", isDirectory: true)
        let rootFolderName = destinationURL.deletingPathExtension().lastPathComponent
        let stagingRoot = stagingParent.appendingPathComponent(rootFolderName.isEmpty ? "MailMCP-Export" : rootFolderName, isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        var sinks: [any MailboxExportSink] = []
        defer {
            for sink in sinks { sink.close() }
            try? fm.removeItem(at: stagingParent)
        }

        // Order matters: EML and Mbox write first so JSONL and HTML can reference their output paths.
        if options.includeEML { sinks.append(try EMLFolderSink(stagingRoot: stagingRoot)) }
        if options.includeMbox { sinks.append(try MboxSink(stagingRoot: stagingRoot)) }
        if options.includeJSONL { sinks.append(try JSONLMetadataSink(stagingRoot: stagingRoot)) }
        if options.includeHTML { sinks.append(try HTMLArchiveSink(stagingRoot: stagingRoot)) }

        var exportedCount = 0
        var skippedCount = 0
        var fullCount = 0
        var textOnlyCount = 0
        var headersOnlyCount = 0
        var folderCounts: [String: Int] = [:]
        var cursor: String?

        let writeWeight = options.packaging == .zip ? 0.78 : (options.includeHTML ? 0.88 : 0.96)
        progress(0.02, "Exporting stored mail…", "Preparing \(expectedTotal.formatted()) messages")

        while true {
            if Task.isCancelled { throw MailboxExportError.cancelled }
            let batch = source.fetchExportBatch(accountID: metadata.accountID, afterContentKey: cursor, limit: batchSize)
            if batch.isEmpty { break }
            cursor = batch.last?.contentKey

            for record in batch {
                if Task.isCancelled { throw MailboxExportError.cancelled }

                let rawEML: Data
                if let diskData = source.readRawEML(relativePath: record.emlPath), !diskData.isEmpty {
                    rawEML = diskData
                } else if options.includeEML || options.includeMbox {
                    // Synthesize minimal header block when the backing file is missing so metadata stays consistent.
                    skippedCount += 1
                    continue
                } else {
                    rawEML = Data()
                }

                let annotatedEML = EMLHeaderInjector.annotate(
                    rawEML,
                    folders: record.folders,
                    labels: record.labels,
                    isGmail: metadata.isGmail
                )

                var refs = ExportWrittenRefs()
                for sink in sinks {
                    refs = try sink.write(record: record, rawEML: rawEML, annotatedEML: annotatedEML, refs: refs)
                }

                exportedCount += 1
                switch record.level {
                case .full: fullCount += 1
                case .text: textOnlyCount += 1
                case .headers: headersOnlyCount += 1
                }
                let membership = record.folders.isEmpty ? [record.primaryFolder] : record.folders
                for folder in membership {
                    folderCounts[folder, default: 0] += 1
                }

                if exportedCount % 25 == 0 || exportedCount == expectedTotal {
                    let ratio = min(1.0, Double(exportedCount) / Double(max(1, expectedTotal)))
                    progress(
                        0.02 + ratio * writeWeight,
                        "Exporting stored mail…",
                        "\(exportedCount.formatted()) of \(expectedTotal.formatted()) messages"
                    )
                }
            }
        }

        if Task.isCancelled { throw MailboxExportError.cancelled }

        let counts = ExportSummaryCounts(
            totalMessages: exportedCount,
            skippedMessages: skippedCount,
            fullCount: fullCount,
            textOnlyCount: textOnlyCount,
            headersOnlyCount: headersOnlyCount,
            folderCounts: folderCounts
        )

        progress(
            options.packaging == .zip ? 0.84 : 0.92,
            options.includeHTML ? "Building HTML archive…" : "Finalizing metadata…",
            "Writing indexes and summary"
        )
        for sink in sinks {
            if Task.isCancelled { throw MailboxExportError.cancelled }
            try sink.finish(metadata: metadata, counts: counts)
        }
        for sink in sinks { sink.close() }

        if Task.isCancelled { throw MailboxExportError.cancelled }

        switch options.packaging {
        case .zip:
            progress(0.90, "Compressing .zip archive…", "Writing \(destinationURL.lastPathComponent)")
            try archiver.archiveDirectory(stagingRoot, to: destinationURL)
        case .folder:
            progress(0.96, "Finalizing export folder…", "Moving to \(destinationURL.lastPathComponent)")
            try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: stagingRoot, to: destinationURL)
        }

        let totalBytes = Self.diskSize(of: destinationURL)
        progress(1.0, "Export complete", "\(exportedCount.formatted()) messages exported")

        return MailboxExportResult(
            outputURL: destinationURL,
            exportedCount: exportedCount,
            skippedCount: skippedCount,
            totalBytes: totalBytes,
            includedSummary: options.selectedTitles.joined(separator: ", ")
        )
    }

    private static func diskSize(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }
}
