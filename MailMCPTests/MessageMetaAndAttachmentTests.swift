import XCTest
@testable import MailMCP

final class MessageMetaAndAttachmentTests: XCTestCase {
    func testParseAuthenticationResultsAndReceivedSPFFallback() {
        let headers = [
            "authentication-results": "mx.example.com; dkim=pass header.i=@sender.example; spf=pass smtp.mailfrom=bounce@sender.example; dmarc=fail (p=REJECT)"
        ]
        let auth = MessageMetaParser.parseAuthentication(headers: headers)
        XCTAssertTrue(auth.hasAnySignal)
        XCTAssertEqual(auth.spf, .pass)
        XCTAssertEqual(auth.dkim, .pass)
        XCTAssertEqual(auth.dmarc, .fail)
        XCTAssertTrue(auth.hasFailure)
        XCTAssertFalse(auth.allPassed)

        let fallbackHeaders = [
            "received-spf": "softfail (google.com: domain of transitioning sender@example.org)"
        ]
        let fallback = MessageMetaParser.parseAuthentication(headers: fallbackHeaders)
        XCTAssertEqual(fallback.spf, .softfail)
        XCTAssertEqual(fallback.dkim, .unknown)
        XCTAssertEqual(fallback.dmarc, .unknown)
    }

    func testMessageMetaInfoAndAttachmentLocalStatesFromCacheStore() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MetaAttach-\(UUID().uuidString)", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: dir)
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        let account = MailAccount(provider: .imap, email: "user@example.com", displayName: "Test", syncScope: .everything)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let contentKey = MailboxCacheStore.contentKey(rfcMessageID: "<msg-123@sender.example>", fallback: "imap|INBOX|42")
        let summary = MailSummary(
            id: "imap|INBOX|42",
            accountID: account.id,
            accountEmail: account.email,
            threadID: "thread-99",
            from: "Sender <sender@sender.example>",
            to: [account.email],
            subject: "Quarterly Report",
            date: now,
            snippet: "See attached.",
            isUnread: false,
            labels: ["INBOX", "Work"],
            mailbox: "INBOX",
            mailboxKind: "inbox",
            rfcMessageID: "<msg-123@sender.example>"
        )

        store.saveMirrorRows([MirrorRow(summary: summary, contentKey: contentKey, uid: 42)])

        let rawEML = Data(
            """
            From: Sender <sender@sender.example>\r
            To: user@example.com\r
            Reply-To: replies@sender.example\r
            Return-Path: <bounce@sender.example>\r
            Message-ID: <msg-123@sender.example>\r
            In-Reply-To: <msg-122@sender.example>\r
            Authentication-Results: mx.example.com; spf=pass; dkim=pass; dmarc=pass\r
            List-Unsubscribe: <mailto:unsub@sender.example>\r
            Subject: Quarterly Report\r
            MIME-Version: 1.0\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            Report body content.
            """.utf8
        )

        // Store at .text first -> attachments should report .remote
        store.saveContent(
            accountID: account.id,
            contentKey: contentKey,
            eml: rawEML,
            level: .text,
            attachments: [
                MailAttachmentMeta(id: "imap:2", filename: "report.pdf", mimeType: "application/pdf", size: 12_345)
            ]
        )

        let attachment = MailAttachmentMeta(id: "imap:2", filename: "report.pdf", mimeType: "application/pdf", size: 12_345)
        let message = MailMessage(
            id: summary.id,
            accountID: account.id,
            accountEmail: account.email,
            threadID: summary.threadID,
            from: summary.from,
            to: summary.to,
            cc: [],
            bcc: [],
            subject: summary.subject,
            date: summary.date,
            body: "Report body content.",
            bodyHTML: nil,
            isUnread: false,
            labels: summary.labels,
            attachments: [attachment],
            mailbox: "INBOX",
            mailboxKind: "inbox",
            rfcMessageID: summary.rfcMessageID
        )

        let textStates = store.attachmentLocalStates(accountID: account.id, messageID: message.id, attachments: [attachment])
        XCTAssertEqual(textStates[attachment.id], .remote)

        let textMeta = store.messageMetaInfo(accountID: account.id, message: message)
        XCTAssertEqual(textMeta.storageLevel, .text)
        XCTAssertEqual(textMeta.replyTo, "replies@sender.example")
        XCTAssertEqual(textMeta.returnPath, "<bounce@sender.example>")
        XCTAssertEqual(textMeta.inReplyTo, "<msg-122@sender.example>")
        XCTAssertEqual(textMeta.rfcMessageID, "<msg-123@sender.example>")
        XCTAssertEqual(textMeta.listUnsubscribe, "<mailto:unsub@sender.example>")
        XCTAssertTrue(textMeta.authentication.allPassed)
        XCTAssertTrue(textMeta.hasRawSource)
        XCTAssertEqual(textMeta.displayFolders, ["Inbox"])

        // Upgrade to .full -> attachment should now report .cached and meta storageLevel == .full
        store.saveContent(
            accountID: account.id,
            contentKey: contentKey,
            eml: rawEML,
            level: .full,
            attachments: [attachment]
        )

        let fullStates = store.attachmentLocalStates(accountID: account.id, messageID: message.id, attachments: [attachment])
        XCTAssertEqual(fullStates[attachment.id], .cached)

        let fullMeta = store.messageMetaInfo(accountID: account.id, message: message)
        XCTAssertEqual(fullMeta.storageLevel, .full)

        let rawPreview = store.rawEMLPreviewText(accountID: account.id, messageID: message.id)
        XCTAssertEqual(rawPreview?.truncated, false)
        XCTAssertTrue(rawPreview?.text.contains("Report body content.") == true)
    }

    func testVaultRegistryHideDockIconDefaultsAndRoundTrips() throws {
        // Legacy JSON without hideDockIconWhenClosed should decode cleanly as false
        let legacyJSON = Data("""
        {
          "vaults": [],
          "mcpExposure": "activeOnly",
          "keepRunningOnCommandQ": true
        }
        """.utf8)
        let decodedLegacy = try JSONCoders.decoder.decode(VaultRegistry.self, from: legacyJSON)
        XCTAssertFalse(decodedLegacy.hideDockIconWhenClosed)

        var updated = decodedLegacy
        updated.hideDockIconWhenClosed = true
        let encoded = try JSONCoders.encoder.encode(updated)
        let roundTripped = try JSONCoders.decoder.decode(VaultRegistry.self, from: encoded)
        XCTAssertTrue(roundTripped.hideDockIconWhenClosed)
    }
}
