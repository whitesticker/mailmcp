import XCTest
@testable import MailMCP

final class MailboxExportTests: XCTestCase {
    private final class MockExportSource: MailboxExportSource, @unchecked Sendable {
        let records: [ExportMessageRecord]
        let emlByPath: [String: Data]

        init(records: [ExportMessageRecord], emlByPath: [String: Data]) {
            self.records = records.sorted { $0.contentKey < $1.contentKey }
            self.emlByPath = emlByPath
        }

        func totalExportableCount(accountID: UUID) -> Int {
            records.count
        }

        func fetchExportBatch(accountID: UUID, afterContentKey: String?, limit: Int) -> [ExportMessageRecord] {
            let filtered: [ExportMessageRecord]
            if let afterContentKey {
                filtered = records.filter { $0.contentKey > afterContentKey }
            } else {
                filtered = records
            }
            return Array(filtered.prefix(limit))
        }

        func readRawEML(relativePath: String) -> Data? {
            emlByPath[relativePath]
        }
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testHeaderInjectorGmailAndNonGmail() {
        let raw = Data("From: alice@example.com\r\nSubject: Hi\r\n\r\nBody\r\n".utf8)

        let gmail = EMLHeaderInjector.annotate(
            raw,
            folders: ["INBOX", "[Gmail]/All Mail"],
            labels: ["\\Seen", "\\Flagged", "Work", "INBOX"],
            isGmail: true
        )
        let gmailText = String(decoding: gmail, as: UTF8.self)
        XCTAssertTrue(gmailText.hasPrefix("X-Gmail-Labels: INBOX,[Gmail]/All Mail,Work\r\n"))
        XCTAssertFalse(gmailText.contains("\\Seen"))
        XCTAssertTrue(gmailText.hasSuffix("From: alice@example.com\r\nSubject: Hi\r\n\r\nBody\r\n"))

        let imap = EMLHeaderInjector.annotate(
            raw,
            folders: ["INBOX", "财务"],
            labels: ["\\Seen"],
            isGmail: false
        )
        let imapText = String(decoding: imap, as: UTF8.self)
        XCTAssertTrue(imapText.hasPrefix("X-MailMCP-Folders: =?UTF-8?B?"))
    }

    func testMboxrdEscapesFromLinesAndNormalizesCRLF() {
        let raw = Data("Subject: Test\r\n\r\nHello\r\nFrom Alice\r\n>From Bob\r\nNot From here\r\n".utf8)
        let escaped = String(decoding: MboxSink.escapeMboxrd(raw), as: UTF8.self)
        XCTAssertFalse(escaped.contains("\r"))
        XCTAssertTrue(escaped.contains("\n>From Alice\n"))
        XCTAssertTrue(escaped.contains("\n>>From Bob\n"))
        XCTAssertTrue(escaped.contains("\nNot From here\n"))
    }

    func testExporterWithMockSourceHandlesCollisionsPaginationAndCSP() throws {
        let tempDir = try makeTempDir("MailMCPExportMock")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let accountID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        var records: [ExportMessageRecord] = []
        var blobs: [String: Data] = [:]

        // 105 messages so HTML pagination spans 2 pages (100 + 5), including 2 with identical subject/date for collision testing.
        for i in 1...105 {
            let key = String(format: "<msg-%04d@example.com>", i)
            let path = "mock/\(i).eml"
            let subject = i <= 2 ? "Duplicate / Subject: Test?" : "Newsletter #\(i)"
            let date = i <= 2 ? baseDate : baseDate.addingTimeInterval(Double(i) * 60)
            let level: EMLLevel = (i == 3) ? .headers : .full

            let rawEML: Data
            if i == 1 {
                rawEML = Data("""
                From: Alice <alice@example.com>\r
                To: Bob <bob@example.com>\r
                Subject: \(subject)\r
                Content-Type: text/html; charset=utf-8\r
                \r
                <p>Hello</p><script>alert(1)</script><img src="https://tracker.example/pixel.png">\r
                """.utf8)
            } else if level == .headers {
                rawEML = Data("From: News <news@example.com>\r\nSubject: \(subject)\r\n\r\n".utf8)
            } else {
                rawEML = Data("From: News <news@example.com>\r\nSubject: \(subject)\r\n\r\nFrom the desk of #\(i)\r\n".utf8)
            }
            blobs[path] = rawEML

            records.append(ExportMessageRecord(
                contentKey: key,
                messageID: "id-\(i)",
                rfcMessageID: key,
                threadID: key,
                primaryFolder: "INBOX",
                folders: i == 1 ? ["INBOX", "Work"] : ["INBOX"],
                labels: i == 1 ? ["\\Flagged"] : [],
                from: i <= 2 ? "Alice <alice@example.com>" : "News <news@example.com>",
                to: ["bob@example.com"],
                cc: [],
                bcc: [],
                subject: subject,
                date: date,
                snippet: "Snippet \(i)",
                isUnread: i == 1,
                isStarred: i == 1,
                level: level,
                emlPath: path,
                emlBytes: Int64(rawEML.count),
                attachments: []
            ))
        }

        let source = MockExportSource(records: records, emlByPath: blobs)
        let exporter = MailboxExporter(source: source, batchSize: 25)
        let destFolder = tempDir.appendingPathComponent("ExportOut", isDirectory: true)
        let metadata = MailboxExportMetadata(
            accountID: accountID,
            accountEmail: "bob@example.com",
            providerTitle: "IMAP / SMTP",
            isGmail: false,
            syncOptionTitle: "Everything",
            exportedAt: baseDate,
            lastSyncedAt: baseDate
        )
        let options = MailboxExportOptions(
            includeEML: true,
            includeMbox: true,
            includeJSONL: true,
            includeHTML: true,
            packaging: .folder
        )

        let result = try exporter.export(metadata: metadata, options: options, destinationURL: destFolder)
        XCTAssertEqual(result.exportedCount, 105)
        XCTAssertEqual(result.skippedCount, 0)
        XCTAssertGreaterThan(result.totalBytes, 0)

        // Verify .eml collision disambiguation produced 105 distinct .eml files.
        let emlDir = destFolder.appendingPathComponent("eml/INBOX/2025", isDirectory: true)
        let emlFiles = try FileManager.default.contentsOfDirectory(atPath: emlDir.path).filter { $0.hasSuffix(".eml") }
        XCTAssertEqual(emlFiles.count, 105)
        XCTAssertTrue(emlFiles.contains { $0.contains("(2).eml") })

        // Verify mbox has escaped ">From the desk" lines.
        let mboxText = try String(contentsOf: destFolder.appendingPathComponent("mbox/INBOX.mbox"), encoding: .utf8)
        XCTAssertTrue(mboxText.contains("\n>From the desk of #4\n"))

        // Verify JSONL line count and summary.json completeness stats.
        let jsonlLines = try String(contentsOf: destFolder.appendingPathComponent("messages.jsonl"), encoding: .utf8)
            .split(separator: "\n")
        XCTAssertEqual(jsonlLines.count, 105)
        let summaryData = try Data(contentsOf: destFolder.appendingPathComponent("summary.json"))
        let summaryObj = try XCTUnwrap(JSONSerialization.jsonObject(with: summaryData) as? [String: Any])
        XCTAssertEqual(summaryObj["totalMessages"] as? Int, 105)
        let completeness = try XCTUnwrap(summaryObj["completeness"] as? [String: Any])
        XCTAssertEqual(completeness["complete"] as? Int, 104)
        XCTAssertEqual(completeness["headersOnly"] as? Int, 1)

        // Verify HTML archive pagination, offline search index, CSP remote image blocking, script stripping, and headers-only notice.
        let indexHTML = try String(contentsOf: destFolder.appendingPathComponent("html/index.html"), encoding: .utf8)
        XCTAssertTrue(indexHTML.contains("Content-Security-Policy"))
        XCTAssertTrue(indexHTML.contains("img-src data:;"))
        XCTAssertTrue(indexHTML.contains(#"<script src="search-index.js"></script>"#))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destFolder.appendingPathComponent("html/folders/inbox-page-1.html").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destFolder.appendingPathComponent("html/folders/inbox-page-2.html").path))

        let searchJS = try String(contentsOf: destFolder.appendingPathComponent("html/search-index.js"), encoding: .utf8)
        XCTAssertTrue(searchJS.hasPrefix("window.__MAILMCP_SEARCH_INDEX__ = "))
        XCTAssertTrue(searchJS.contains("Newsletter #105"))
        XCTAssertTrue(searchJS.contains("From the desk of #4"))
        XCTAssertFalse(searchJS.contains("</script>"))

        let msg1HTML = try String(contentsOf: destFolder.appendingPathComponent("html/messages/01/msg-000001.html"), encoding: .utf8)
        XCTAssertTrue(msg1HTML.contains(#"default-src 'none'; style-src 'unsafe-inline'; img-src data:;"#))
        XCTAssertFalse(msg1HTML.contains("<script>"))
        XCTAssertTrue(msg1HTML.contains("Open original .eml file"))

        let msg3HTML = try String(contentsOf: destFolder.appendingPathComponent("html/messages/03/msg-000003.html"), encoding: .utf8)
        XCTAssertTrue(msg3HTML.contains("Only headers were stored locally"))
    }

    func testCacheStoreDeduplicatesExcludesRemovedMailAndTagsAndZips() throws {
        let tempDir = try makeTempDir("MailMCPExportCache")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeDir = tempDir.appendingPathComponent("cache", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: storeDir)
        defer { store.close() }

        let account = MailAccount(provider: .gmail, email: "user@gmail.com", syncScope: .everything, syncSchedule: .manual)
        let date = Date(timeIntervalSince1970: 1_760_100_000)

        // Message A lives in INBOX, Work, and [Gmail]/All Mail — should be exported ONCE under INBOX with X-Gmail-Labels.
        let keyA = "<alpha@gmail.com>"
        let emlA = Data("From: Carol <carol@example.com>\r\nTo: user@gmail.com\r\nSubject: Project Alpha\r\nMessage-ID: \(keyA)\r\n\r\nHello Alpha\r\n".utf8)
        store.saveContent(accountID: account.id, contentKey: keyA, eml: emlA, level: .full, rawSize: emlA.count)

        let rowAInbox = MirrorRow(
            summary: MailSummary(
                id: "imap:INBOX:1", accountID: account.id, accountEmail: account.email,
                threadID: keyA, from: "Carol <carol@example.com>", to: [account.email],
                subject: "Project Alpha", date: date, snippet: "Hello Alpha",
                isUnread: false, labels: ["\\Seen", "\\Flagged"], mailbox: "INBOX",
                mailboxKind: MailboxKind.inbox.rawValue, rfcMessageID: keyA
            ),
            contentKey: keyA, uid: 1
        )
        let rowAWork = MirrorRow(
            summary: MailSummary(
                id: "imap:Work:2", accountID: account.id, accountEmail: account.email,
                threadID: keyA, from: "Carol <carol@example.com>", to: [account.email],
                subject: "Project Alpha", date: date, snippet: "Hello Alpha",
                isUnread: true, labels: [], mailbox: "Work",
                mailboxKind: MailboxKind.other.rawValue, rfcMessageID: keyA
            ),
            contentKey: keyA, uid: 2
        )
        let rowAAll = MirrorRow(
            summary: MailSummary(
                id: "imap:[Gmail]/All Mail:3", accountID: account.id, accountEmail: account.email,
                threadID: keyA, from: "Carol <carol@example.com>", to: [account.email],
                subject: "Project Alpha", date: date, snippet: "Hello Alpha",
                isUnread: false, labels: [], mailbox: "[Gmail]/All Mail",
                mailboxKind: MailboxKind.all.rawValue, rfcMessageID: keyA
            ),
            contentKey: keyA, uid: 3
        )

        // Message B will be deleted from server and kept locally (removed_at != nil) — must NOT be exported.
        let keyB = "<deleted@gmail.com>"
        let emlB = Data("From: Dave <dave@example.com>\r\nSubject: Deleted Copy\r\nMessage-ID: \(keyB)\r\n\r\nGone\r\n".utf8)
        store.saveContent(accountID: account.id, contentKey: keyB, eml: emlB, level: .full, rawSize: emlB.count)
        let rowB = MirrorRow(
            summary: MailSummary(
                id: "imap:INBOX:4", accountID: account.id, accountEmail: account.email,
                threadID: keyB, from: "Dave <dave@example.com>", to: [account.email],
                subject: "Deleted Copy", date: date, snippet: "Gone",
                isUnread: false, labels: [], mailbox: "INBOX",
                mailboxKind: MailboxKind.inbox.rawValue, rfcMessageID: keyB
            ),
            contentKey: keyB, uid: 4
        )

        store.saveMirrorRows([rowAInbox, rowAWork, rowAAll, rowB])
        // Add a local tag to Message A to ensure local tags are NOT exported.
        store.applyTags(
            accountID: account.id,
            messageIDs: [rowAInbox.summary.id],
            threadIDs: [],
            add: ["secret-local-tag"],
            remove: [],
            source: "test"
        )

        // Delete row B and keep its copy in removed-mail.noindex.
        store.deleteRows(accountID: account.id, ids: [rowB.summary.id])
        store.removeOrphanContents(accountID: account.id, keepRemoved: true)

        // Snapshot and exportable count must see only Message A (not the removed copy B).
        let snap = store.exportSnapshot(account: account, syncOptionTitle: "Everything", isSyncing: false, syncProgressText: nil)
        XCTAssertEqual(snap.totalMessages, 1)
        XCTAssertEqual(snap.fullCount, 1)
        XCTAssertEqual(store.totalExportableCount(accountID: account.id), 1)

        // Export to real .zip archive using DittoZipArchiver.
        let zipURL = tempDir.appendingPathComponent("MailMCP-Export-user@gmail.com-2026-12-05.zip")
        let exporter = MailboxExporter(source: store)
        let metadata = MailboxExportMetadata(
            accountID: account.id,
            accountEmail: account.email,
            providerTitle: account.provider.title,
            isGmail: true,
            syncOptionTitle: "Everything",
            exportedAt: date,
            lastSyncedAt: date
        )
        let options = MailboxExportOptions(
            includeEML: true,
            includeMbox: false,
            includeJSONL: true,
            includeHTML: false,
            packaging: .zip
        )

        let result = try exporter.export(metadata: metadata, options: options, destinationURL: zipURL)
        XCTAssertEqual(result.exportedCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: zipURL.path))
        XCTAssertGreaterThan(result.totalBytes, 0)

        // Unzip via ditto and inspect exported contents.
        let unpackDir = tempDir.appendingPathComponent("unpacked", isDirectory: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zipURL.path, unpackDir.path]
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)

        let root = unpackDir.appendingPathComponent("MailMCP-Export-user@gmail.com-2026-12-05", isDirectory: true)
        let jsonl = try String(contentsOf: root.appendingPathComponent("messages.jsonl"), encoding: .utf8)
        XCTAssertTrue(jsonl.contains("Project Alpha"))
        XCTAssertFalse(jsonl.contains("Deleted Copy"))
        XCTAssertFalse(jsonl.contains("secret-local-tag"))
        XCTAssertTrue(jsonl.contains(#""isStarred":true"#))
        XCTAssertTrue(jsonl.contains(#""isUnread":true"#))
        XCTAssertTrue(jsonl.contains(#""primaryFolder":"INBOX""#))

        let inboxDir = root.appendingPathComponent("eml/INBOX/2025", isDirectory: true)
        let emlNames = try FileManager.default.contentsOfDirectory(atPath: inboxDir.path)
        XCTAssertEqual(emlNames.count, 1)
        let exportedEML = try String(contentsOf: inboxDir.appendingPathComponent(emlNames[0]), encoding: .utf8)
        XCTAssertTrue(exportedEML.hasPrefix("X-Gmail-Labels: "))
        XCTAssertTrue(exportedEML.contains("Work"))
        XCTAssertTrue(exportedEML.contains("[Gmail]/All Mail"))
    }

    func testValidationErrors() throws {
        let tempDir = try makeTempDir("MailMCPExportErrors")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let emptySource = MockExportSource(records: [], emlByPath: [:])
        let exporter = MailboxExporter(source: emptySource)
        let meta = MailboxExportMetadata(
            accountID: UUID(),
            accountEmail: "empty@example.com",
            providerTitle: "IMAP / SMTP",
            isGmail: false,
            syncOptionTitle: "Headers only",
            exportedAt: Date(),
            lastSyncedAt: nil
        )
        let dest = tempDir.appendingPathComponent("out.zip")

        XCTAssertThrowsError(
            try exporter.export(
                metadata: meta,
                options: MailboxExportOptions(includeEML: false, includeMbox: false, includeJSONL: false, includeHTML: false),
                destinationURL: dest
            )
        )
        XCTAssertThrowsError(
            try exporter.export(metadata: meta, options: MailboxExportOptions(), destinationURL: dest)
        )
    }
}
