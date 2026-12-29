import XCTest
@testable import MailMCP

final class MCPResponseFormatterTests: XCTestCase {
    private let accountA = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let accountB = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

    private func decodeJSON(_ text: String) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return try XCTUnwrap(obj as? [String: Any])
    }

    // MARK: - list_accounts

    func testFormatAccountsHoistsSingleVaultAndOmitsEmptyFields() throws {
        let inputs = [
            MCPResponseFormatter.AccountInput(
                id: accountA,
                email: "alice@example.com",
                provider: "imap",
                displayName: "alice@example.com",
                lastError: "",
                vaultID: "VAULT-1",
                vaultName: "Primary"
            ),
            MCPResponseFormatter.AccountInput(
                id: accountB,
                email: "bob@example.com",
                provider: "gmail",
                displayName: "Bob Work",
                lastError: "Token expired",
                vaultID: "VAULT-1",
                vaultName: "Primary"
            )
        ]

        let json = try MCPResponseFormatter.formatAccounts(inputs)
        XCTAssertFalse(json.contains("\n"), "response should be compact JSON")
        let root = try decodeJSON(json)
        let vault = try XCTUnwrap(root["vault"] as? [String: Any])
        XCTAssertEqual(vault["id"] as? String, "VAULT-1")
        XCTAssertEqual(vault["name"] as? String, "Primary")
        XCTAssertNil(root["vaults"])

        let accounts = try XCTUnwrap(root["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts.count, 2)
        XCTAssertNil(accounts[0]["display_name"], "display_name identical to email is omitted")
        XCTAssertNil(accounts[0]["last_error"], "empty last_error is omitted")
        XCTAssertNil(accounts[0]["vault_id"], "single vault_id is hoisted to top-level")
        XCTAssertEqual(accounts[1]["display_name"] as? String, "Bob Work")
        XCTAssertEqual(accounts[1]["last_error"] as? String, "Token expired")
    }

    func testFormatAccountsPreservesVaultIDsWhenMultipleVaults() throws {
        let inputs = [
            MCPResponseFormatter.AccountInput(
                id: accountA, email: "alice@example.com", provider: "imap",
                displayName: "Alice", lastError: nil, vaultID: "V1", vaultName: "Personal"
            ),
            MCPResponseFormatter.AccountInput(
                id: accountB, email: "bob@example.com", provider: "gmail",
                displayName: "Bob", lastError: nil, vaultID: "V2", vaultName: "Work"
            )
        ]
        let root = try decodeJSON(try MCPResponseFormatter.formatAccounts(inputs))
        XCTAssertNil(root["vault"])
        let vaults = try XCTUnwrap(root["vaults"] as? [[String: Any]])
        XCTAssertEqual(vaults.count, 2)
        let accounts = try XCTUnwrap(root["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts[0]["vault_id"] as? String, "V1")
        XCTAssertEqual(accounts[1]["vault_id"] as? String, "V2")
    }

    // MARK: - get_message

    func testFormatMessageOmitsHTMLByDefaultAndPreservesActionableFields() throws {
        let message = MailMessage(
            id: "imap|INBOX|42",
            accountID: accountA,
            accountEmail: "alice@example.com",
            threadID: "<msg-1@example.com>",
            from: "sender@example.com",
            to: ["alice@example.com"],
            cc: [],
            bcc: [],
            subject: "Order update",
            date: baseDate,
            body: "Line 1  \r\n\r\n\r\n\r\nLine 2\r\n",
            bodyHTML: "<html><body><style>body{color:red}</style><p>Line 1</p><p>Line 2</p></body></html>",
            isUnread: false,
            labels: [],
            attachments: [MailAttachmentMeta(id: "imap:2", filename: "invoice.pdf", mimeType: "application/pdf", size: 1024)],
            mailbox: "INBOX",
            mailboxKind: "inbox",
            rfcMessageID: "<msg-1@example.com>",
            tags: ["receipts"]
        )

        let compactJSON = try MCPResponseFormatter.formatMessage(message, includeHTML: false)
        XCTAssertFalse(compactJSON.contains("\\/"))
        let obj = try decodeJSON(compactJSON)
        XCTAssertEqual(obj["body"] as? String, "Line 1\n\nLine 2")
        XCTAssertNil(obj["bodyHTML"])
        XCTAssertEqual(obj["hasHTML"] as? Bool, true)
        XCTAssertNil(obj["cc"])
        XCTAssertNil(obj["bcc"])
        XCTAssertNil(obj["labels"])
        XCTAssertNil(obj["mailboxKind"], "INBOX/inbox is redundant")
        XCTAssertNil(obj["rfcMessageID"], "identical to threadID")
        XCTAssertEqual(obj["tags"] as? [String], ["receipts"])
        XCTAssertEqual((obj["attachments"] as? [[String: Any]])?.count, 1)
        let link = try XCTUnwrap(obj["link"] as? String)
        XCTAssertEqual(MessageLink(url: try XCTUnwrap(URL(string: link)))?.messageID, "imap|INBOX|42")

        // Opt-in include_html restores bodyHTML verbatim.
        let withHTML = try decodeJSON(try MCPResponseFormatter.formatMessage(message, includeHTML: true))
        XCTAssertEqual(withHTML["bodyHTML"] as? String, message.bodyHTML)
        XCTAssertNil(withHTML["hasHTML"])
    }

    func testFormatMessageFallsBackToHTMLPlainTextWhenBodyIsEmptyOrMarkup() throws {
        let htmlOnly = MailMessage(
            id: "imap|INBOX|99",
            accountID: accountA,
            accountEmail: "alice@example.com",
            from: "store@example.com",
            to: ["alice@example.com"],
            cc: [],
            bcc: [],
            subject: "Receipt",
            date: baseDate,
            body: "",
            bodyHTML: "<html><body><h1>Thank you</h1><p>Total: $42.00</p></body></html>",
            isUnread: true,
            labels: ["\\Seen"],
            attachments: [],
            mailbox: "[Gmail]/Spam",
            mailboxKind: "spam",
            rfcMessageID: "<distinct@example.com>"
        )

        let obj = try decodeJSON(try MCPResponseFormatter.formatMessage(htmlOnly, includeHTML: false))
        let body = try XCTUnwrap(obj["body"] as? String)
        XCTAssertTrue(body.contains("Thank you"))
        XCTAssertTrue(body.contains("$42.00"))
        XCTAssertEqual(obj["mailboxKind"] as? String, "spam", "kept when mailbox name differs from canonical kind")
        XCTAssertEqual(obj["rfcMessageID"] as? String, "<distinct@example.com>", "kept when distinct from threadID")
    }

    // MARK: - get_thread

    func testFormatThreadDeduplicatesHeadersAndTrimsFollowUpQuotesOnly() throws {
        let firstBody = "Initial question.\n\nOn Mon, Jan 1, 2026 at 9:00 AM Prior <p@example.com> wrote:\n> Earlier external quote kept on first message."
        let replyBody = "Sounds good, approved!\n\nOn Mon, Jan 1, 2026 at 10:00 AM Alice <alice@example.com> wrote:\n> Initial question.\n> > Earlier external quote kept on first message."

        let msg0 = MailMessage(
            id: "imap|INBOX|1", accountID: accountA, accountEmail: "alice@example.com", threadID: "thread-1",
            from: "alice@example.com", to: ["bob@example.com"], cc: [], bcc: [],
            subject: "Project Plan", date: baseDate, body: firstBody, bodyHTML: "<p>Initial</p>",
            isUnread: false, labels: [], attachments: []
        )
        let msg1 = MailMessage(
            id: "imap|INBOX|2", accountID: accountA, accountEmail: "alice@example.com", threadID: "thread-1",
            from: "bob@example.com", to: ["alice@example.com"], cc: [], bcc: [],
            subject: "Project Plan", date: baseDate.addingTimeInterval(600), body: replyBody, bodyHTML: "<p>Reply</p>",
            isUnread: true, labels: [], attachments: []
        )

        let response = LocalThreadResponse(
            account: "alice@example.com",
            accountID: accountA.uuidString,
            threadID: "thread-1",
            total: 2,
            returned: 2,
            hasOlder: false,
            nextCursor: nil,
            messages: [msg0, msg1],
            unavailable: [],
            freshness: MailboxFreshness(syncedAt: baseDate, syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true),
            note: "Oldest first."
        )

        let root = try decodeJSON(try MCPResponseFormatter.formatThread(response))
        XCTAssertNil(root["unavailable"], "empty unavailable omitted")
        let messages = try XCTUnwrap(root["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)

        // First message keeps its subject, full body (never trims index 0), and link; drops repeated account/thread ids.
        XCTAssertNil(messages[0]["accountID"])
        XCTAssertNil(messages[0]["accountEmail"])
        XCTAssertNil(messages[0]["threadID"])
        XCTAssertEqual(messages[0]["subject"] as? String, "Project Plan")
        XCTAssertTrue((messages[0]["body"] as? String)?.contains("Earlier external quote") == true)
        XCTAssertNil(messages[0]["quotesTrimmed"])
        XCTAssertNotNil(messages[0]["link"])

        // Follow-up omits identical subject and trims quoted reply.
        XCTAssertNil(messages[1]["subject"], "identical subject omitted on follow-up")
        XCTAssertEqual(messages[1]["body"] as? String, "Sounds good, approved!")
        XCTAssertEqual(messages[1]["quotesTrimmed"] as? Bool, true)
        XCTAssertNotNil(messages[1]["link"])

        // Opt-in include_quotes preserves quoted text.
        let fullQuotesRoot = try decodeJSON(try MCPResponseFormatter.formatThread(response, includeQuotes: true))
        let fullMsgs = try XCTUnwrap(fullQuotesRoot["messages"] as? [[String: Any]])
        XCTAssertTrue((fullMsgs[1]["body"] as? String)?.contains("Initial question.") == true)
        XCTAssertNil(fullMsgs[1]["quotesTrimmed"])
    }

    // MARK: - search_messages

    func testFormatSearchFoldsHealthyZeroMatchAccountsPreservingStalenessAndWarnings() throws {
        let fresh = MailboxFreshness(syncedAt: baseDate, syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true)
        let olderFresh = MailboxFreshness(syncedAt: baseDate.addingTimeInterval(-3600), syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true)
        let syncingFresh = MailboxFreshness(syncedAt: baseDate, syncState: "syncing", syncProgress: "INBOX", syncIssue: nil, syncOption: "everything", bodiesSearchable: true)

        var reports: [LocalAccountReport] = [
            LocalAccountReport(account: "match@example.com", accountID: accountA.uuidString, status: MailSearchStatus.ok, total: 1, complete: true, incompleteFolders: nil, freshness: fresh),
            LocalAccountReport(account: "syncing@example.com", accountID: accountB.uuidString, status: MailSearchStatus.noMatches, total: 0, complete: true, incompleteFolders: nil, freshness: syncingFresh)
        ]
        for i in 0..<10 {
            reports.append(LocalAccountReport(
                account: "idle\(i)@example.com",
                accountID: UUID().uuidString,
                status: MailSearchStatus.noMatches,
                total: 0,
                complete: true,
                incompleteFolders: nil,
                freshness: i == 0 ? olderFresh : fresh
            ))
        }

        let summary = MailSummary(
            id: "imap|INBOX|7",
            accountID: accountA,
            accountEmail: "match@example.com",
            threadID: "<t7@example.com>",
            from: "billing@example.com",
            to: ["match@example.com"],
            subject: "Invoice #7",
            date: baseDate,
            snippet: "Your invoice is ready",
            isUnread: false,
            labels: [],
            mailbox: "INBOX",
            mailboxKind: "inbox",
            rfcMessageID: "<t7@example.com>"
        )

        let searchResponse = LocalSearchResponse(
            status: MailSearchStatus.ok,
            query: "invoice",
            mailbox: "everywhere",
            total: 1,
            returned: 1,
            limit: 20,
            hasMore: false,
            nextCursor: nil,
            accounts: reports,
            messages: [summary],
            note: "Local results. Check each account's freshness.syncedAt; if it is too old for the question, call sync_accounts and search again."
        )

        let root = try decodeJSON(try MCPResponseFormatter.formatSearch(searchResponse))
        let shownAccounts = try XCTUnwrap(root["accounts"] as? [[String: Any]])
        XCTAssertEqual(shownAccounts.count, 2, "only matched + syncing accounts expanded")
        XCTAssertEqual(shownAccounts[0]["account"] as? String, "match@example.com")
        XCTAssertNil(shownAccounts[0]["accountID"], "omitted when emails are unique across searched accounts")
        XCTAssertEqual(shownAccounts[1]["account"] as? String, "syncing@example.com")

        let other = try XCTUnwrap(root["otherAccounts"] as? [String: Any])
        XCTAssertEqual(other["count"] as? Int, 10)
        XCTAssertEqual(other["complete"] as? Bool, true)
        XCTAssertNotNil(other["oldestSyncedAt"])
        XCTAssertNotNil(other["newestSyncedAt"])
        XCTAssertNil(root["note"], "routine ok note omitted")

        let msgs = try XCTUnwrap(root["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs[0]["accountEmail"] as? String, "match@example.com")
        XCTAssertNil(msgs[0]["accountID"], "unique email omitted on message; present in accounts[] and link")
        XCTAssertNil(msgs[0]["rfcMessageID"])
        XCTAssertNil(msgs[0]["labels"])
        XCTAssertNotNil(msgs[0]["link"])

        // include_all_accounts=true expands all 12 accounts.
        let expanded = try decodeJSON(try MCPResponseFormatter.formatSearch(searchResponse, includeAllAccounts: true))
        XCTAssertEqual((expanded["accounts"] as? [[String: Any]])?.count, 12)
        XCTAssertNil(expanded["otherAccounts"])
    }

    func testFormatSearchKeepsAccountIDOnMessagesWhenEmailsCollideAcrossVaults() throws {
        let fresh = MailboxFreshness(syncedAt: baseDate, syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true)
        let reports = [
            LocalAccountReport(account: "dup@example.com", accountID: accountA.uuidString, status: MailSearchStatus.ok, total: 1, complete: true, incompleteFolders: nil, freshness: fresh),
            LocalAccountReport(account: "dup@example.com", accountID: accountB.uuidString, status: MailSearchStatus.noMatches, total: 0, complete: true, incompleteFolders: nil, freshness: fresh)
        ]
        let summary = MailSummary(
            id: "imap|INBOX|1", accountID: accountA, accountEmail: "dup@example.com",
            from: "x@example.com", to: [], subject: "Hi", date: baseDate, snippet: "Hello", isUnread: false, labels: []
        )
        let response = LocalSearchResponse(
            status: MailSearchStatus.ok, query: "", mailbox: "everywhere", total: 1, returned: 1, limit: 20,
            hasMore: false, nextCursor: nil, accounts: reports, messages: [summary], note: ""
        )

        let root = try decodeJSON(try MCPResponseFormatter.formatSearch(response))
        let msgs = try XCTUnwrap(root["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs[0]["accountID"] as? String, accountA.uuidString)
    }

    // MARK: - inbox_digest, list_folders, list_threads

    func testFormatDigestDeduplicatesAgingMessagesAndTopSenderNames() throws {
        let oldMsg = MailSummary(
            id: "imap|INBOX|5", accountID: accountA, accountEmail: "alice@example.com",
            from: "boss@example.com", to: ["alice@example.com"], subject: "Review",
            date: baseDate.addingTimeInterval(-10 * 86400), snippet: "Please review",
            isUnread: true, labels: [], mailbox: "INBOX", mailboxKind: "inbox", rfcMessageID: "<5@example.com>"
        )
        let digest = InboxDigest(
            account: "alice@example.com",
            inboxTotal: 100,
            inboxUnread: 5,
            snoozed: 0,
            needsReply: [oldMsg],
            agingUnread: [oldMsg],
            topSenders: [MailContact(address: "boss@example.com", name: "boss@example.com", count: 3)],
            note: "From the local Inbox.",
            freshness: MailboxFreshness(syncedAt: baseDate, syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true)
        )

        let root = try decodeJSON(try MCPResponseFormatter.formatDigest(digest, accountID: accountA))
        XCTAssertEqual(root["accountID"] as? String, accountA.uuidString)
        XCTAssertEqual(root["agingUnreadIDs"] as? [String], ["imap|INBOX|5"])
        XCTAssertNil(root["agingUnread"])
        XCTAssertNil(root["note"])

        let needsReply = try XCTUnwrap(root["needsReply"] as? [[String: Any]])
        XCTAssertNil(needsReply[0]["accountID"])
        XCTAssertNil(needsReply[0]["mailbox"])
        XCTAssertNil(needsReply[0]["isUnread"])
        XCTAssertNotNil(needsReply[0]["link"])

        let senders = try XCTUnwrap(root["topSenders"] as? [[String: Any]])
        XCTAssertEqual(senders[0]["address"] as? String, "boss@example.com")
        XCTAssertNil(senders[0]["name"], "identical name omitted")
    }

    func testFormatFoldersOmitsSelectableTrueAndUnescapesSlashes() throws {
        let folders = [
            MailFolderCount(name: "[Gmail]", messages: nil, unseen: nil, selectable: false),
            MailFolderCount(name: "[Gmail]/All Mail", messages: 100, unseen: 5, selectable: true)
        ]
        let fresh = MailboxFreshness(syncedAt: baseDate, syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true)
        let json = try MCPResponseFormatter.formatFolders(account: "alice@example.com", folders: folders, freshness: fresh)
        XCTAssertTrue(json.contains("[Gmail]/All Mail"))
        XCTAssertFalse(json.contains("\\/"))
        let root = try decodeJSON(json)
        XCTAssertNil(root["note"])
        let rows = try XCTUnwrap(root["folders"] as? [[String: Any]])
        XCTAssertEqual(rows[0]["selectable"] as? Bool, false)
        XCTAssertNil(rows[1]["selectable"])
    }

    func testFormatSearchSingleAccountHoistsAccountMetadataToTopLevel() throws {
        let fresh = MailboxFreshness(syncedAt: baseDate, syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true)
        let report = LocalAccountReport(account: "alice@example.com", accountID: accountA.uuidString, status: MailSearchStatus.ok, total: 1, complete: true, incompleteFolders: nil, freshness: fresh)
        let summary = MailSummary(
            id: "imap|INBOX|10", accountID: accountA, accountEmail: "alice@example.com",
            from: "bob@example.com", to: ["alice@example.com"], subject: "Hello",
            date: baseDate, snippet: "Snippet", isUnread: false, labels: []
        )
        let response = LocalSearchResponse(
            status: MailSearchStatus.ok, query: "hello", mailbox: "everywhere", total: 1, returned: 1, limit: 20,
            hasMore: false, nextCursor: nil, accounts: [report], messages: [summary], note: ""
        )
        let root = try decodeJSON(try MCPResponseFormatter.formatSearch(response))
        let accounts = try XCTUnwrap(root["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts.count, 1)
        XCTAssertEqual(accounts[0]["accountID"] as? String, accountA.uuidString)
        let msgs = try XCTUnwrap(root["messages"] as? [[String: Any]])
        XCTAssertNil(msgs[0]["accountID"])
        XCTAssertNil(msgs[0]["accountEmail"])
        XCTAssertNotNil(msgs[0]["link"])
    }

    func testToolDefinitionsExposeOptInFlagsAndStayCompact() throws {
        let defs = MailMCPTools.definitions
        let byName = Dictionary(uniqueKeysWithValues: defs.compactMap { def -> (String, [String: Any])? in
            guard let name = def["name"] as? String else { return nil }
            return (name, def)
        })
        let getMessageProps = ((byName["get_message"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertNotNil(getMessageProps?["include_html"])
        let getThreadProps = ((byName["get_thread"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertNotNil(getThreadProps?["include_html"])
        XCTAssertNotNil(getThreadProps?["include_quotes"])
        let searchProps = ((byName["search_messages"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertNotNil(searchProps?["include_all_accounts"])

        let serialized = try MCPResponseFormatter.encodeJSONObject(defs)
        XCTAssertLessThan(serialized.count, 16_500, "compact tool definitions should save significant per-turn tokens")
    }

    // MARK: - MCPHTMLContent (Option A smart HTML extraction)

    func testHTMLMarkdownLitePreservesTablesEmptyMiddleCellsAndActionableLinks() throws {
        let html = """
        <html><head><style>.btn{color:blue}</style></head><body>
        <table><tr><td></td><td><p>Hi Alice, your order shipped.</p></td><td></td></tr></table>
        <table>
          <tr><th>Item</th><th>Discount</th><th>Total</th></tr>
          <tr><td>USB-C Cable</td><td></td><td>$19.98</td></tr>
        </table>
        <p><a href="https://carrier.example.com/track?id=12345&amp;ref=mail">Track Package</a></p>
        <p><a href="https://carrier.example.com/track?id=12345&amp;ref=mail">Track Package Again</a></p>
        <p><a href="https://shop.example.com/invoice/99"><img src="btn.png" alt="Download Invoice"></a></p>
        <footer>
          <a href="https://shop.example.com/unsubscribe?u=1">Unsubscribe</a>
          <a href="https://twitter.com/shop">Twitter</a>
          <a href="https://shop.example.com/pixel"><img src="spacer.gif" alt="spacer"></a>
        </footer>
        </body></html>
        """

        // Simulate MIMEParser pre-flattening HTML-only mail into `body` with zero URLs.
        let flattened = MailText.plainText(fromHTML: html)
        XCTAssertFalse(flattened.contains("https://"), "MailText.plainText strips links")

        let extracted = MCPHTMLContent.extract(body: flattened, html: html)
        XCTAssertTrue(extracted.links.isEmpty, "links are inline in Markdown-lite body")
        XCTAssertEqual(extracted.linksOmitted, 0)
        XCTAssertTrue(extracted.body.contains("Hi Alice, your order shipped."))
        XCTAssertFalse(extracted.body.contains("| Hi Alice"), "single-cell layout table must not get stray pipes")
        XCTAssertTrue(extracted.body.contains("Item | Discount | Total"))
        XCTAssertTrue(extracted.body.contains("USB-C Cable |  | $19.98"), "interior empty cell must keep column position")
        XCTAssertTrue(extracted.body.contains("[Track Package](https://carrier.example.com/track?id=12345&ref=mail)"))
        XCTAssertTrue(extracted.body.contains("Track Package Again"), "duplicate URL still keeps visible label")
        XCTAssertEqual(extracted.body.components(separatedBy: "https://carrier.example.com/track?id=12345&ref=mail").count - 1, 1, "duplicate URL expanded only once")
        XCTAssertTrue(extracted.body.contains("[Download Invoice](https://shop.example.com/invoice/99)"), "image-only CTA uses meaningful alt")
        XCTAssertTrue(extracted.body.contains("[Unsubscribe](https://shop.example.com/unsubscribe?u=1)"), "unsubscribe survives as low-priority task when under budget")
        XCTAssertFalse(extracted.body.contains("twitter.com"), "social link URL filtered out")
        XCTAssertFalse(extracted.body.contains("shop.example.com/pixel"), "spacer image link filtered out")
    }

    func testPlainTextWithFooterHomepageStillExtractsMissingHTMLInvoiceLink() throws {
        let plain = "Hi Alice,\n\nYour invoice #42 is ready.\n\nVisit us at https://shop.example.com."
        let html = """
        <html><body>
        <p>Hi Alice, your invoice #42 is ready.</p>
        <p><a href="https://billing.example.com/invoice/42?sig=abc&amp;exp=999">Download Invoice</a></p>
        <p><a href="https://shop.example.com">Shop Homepage</a></p>
        </body></html>
        """
        let msg = MailMessage(
            id: "imap|INBOX|56", accountID: accountA, accountEmail: "alice@example.com",
            from: "billing@shop.example.com", to: ["alice@example.com"], cc: [], bcc: [],
            subject: "Invoice #42", date: baseDate, body: plain, bodyHTML: html,
            isUnread: true, labels: [], attachments: []
        )
        let obj = try decodeJSON(try MCPResponseFormatter.formatMessage(msg, includeHTML: false))
        let links = try XCTUnwrap(obj["links"] as? [[String: Any]])
        XCTAssertEqual(links.count, 1, "homepage already in plain text is skipped; missing invoice link is preserved")
        XCTAssertEqual(links[0]["text"] as? String, "Download Invoice")
        XCTAssertEqual(links[0]["url"] as? String, "https://billing.example.com/invoice/42?sig=abc&exp=999")
    }

    func testLongSignedActionLastWithImageOnlyLabelSurvivesLinkCapAndReportsOmitted() throws {
        var anchors = ""
        for i in 1...22 {
            anchors += "<p><a href=\"https://shop.example.com/promo/\(i)\">Promo Item \(i)</a></p>\n"
        }
        let longSig = String(repeating: "a1b2", count: 100) // >400 chars
        let actionURL = "https://billing.example.com/invoice/download?order=99&sig=\(longSig)"
        anchors += "<p><a href=\"\(actionURL.replacingOccurrences(of: "&", with: "&amp;"))\"><img src=\"btn.png\" alt=\"Download Invoice\"></a></p>"
        let html = "<html><body>\(anchors)</body></html>"

        let rendered = MCPHTMLContent.markdownLiteWithStats(fromHTML: html)
        XCTAssertTrue(rendered.body.contains("[Download Invoice](\(actionURL))"), "high-value signed action link last must survive cap and length filter")
        XCTAssertEqual(rendered.linksOmitted, 3, "23 qualifying links with cap 20 leaves 3 omitted")
    }

    func testThreadQuoteTrimmingPreservesUnmatchedConditionInlineReplyAndTrimsChineseDuplicate() throws {
        // 1. Regression: Message 2 quotes a separate approval condition not in Message 1 -> MUST NOT trim.
        let m0 = MailMessage(
            id: "imap|INBOX|10", accountID: accountA, accountEmail: "alice@example.com", threadID: "t-cond",
            from: "alice@example.com", to: ["bob@example.com"], cc: [], bcc: [],
            subject: "Launch", date: baseDate, body: "Ship Friday?", bodyHTML: nil,
            isUnread: false, labels: [], attachments: []
        )
        let m1 = MailMessage(
            id: "imap|INBOX|11", accountID: accountA, accountEmail: "alice@example.com", threadID: "t-cond",
            from: "bob@example.com", to: ["alice@example.com"], cc: [], bcc: [],
            subject: "Launch", date: baseDate.addingTimeInterval(60),
            body: "Yes\n\nOn Mon, Dec 28, 2026 Approver <fin@example.com> wrote:\n> Only after payment clears.",
            bodyHTML: nil, isUnread: true, labels: [], attachments: []
        )
        let condResp = LocalThreadResponse(
            account: "alice@example.com", accountID: accountA.uuidString, threadID: "t-cond",
            total: 2, returned: 2, hasOlder: false, nextCursor: nil,
            messages: [m0, m1], unavailable: [],
            freshness: MailboxFreshness(syncedAt: baseDate, syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true),
            note: ""
        )
        let condRoot = try decodeJSON(try MCPResponseFormatter.formatThread(condResp))
        let condMsgs = try XCTUnwrap(condRoot["messages"] as? [[String: Any]])
        XCTAssertTrue((condMsgs[1]["body"] as? String)?.contains("Only after payment clears.") == true)
        XCTAssertNil(condMsgs[1]["quotesTrimmed"])

        // 2. Regression: Inline answer appended inside/below quote -> MUST NOT trim.
        let m1Inline = MailMessage(
            id: "imap|INBOX|12", accountID: accountA, accountEmail: "alice@example.com", threadID: "t-cond",
            from: "bob@example.com", to: ["alice@example.com"], cc: [], bcc: [],
            subject: "Launch", date: baseDate.addingTimeInterval(120),
            body: "See below.\n\nOn Mon, Dec 28, 2026 Alice <alice@example.com> wrote:\n> Ship Friday?\nActually let's move to Monday.",
            bodyHTML: nil, isUnread: true, labels: [], attachments: []
        )
        let inlineResp = LocalThreadResponse(
            account: "alice@example.com", accountID: accountA.uuidString, threadID: "t-cond",
            total: 2, returned: 2, hasOlder: false, nextCursor: nil,
            messages: [m0, m1Inline], unavailable: [],
            freshness: condResp.freshness, note: ""
        )
        let inlineRoot = try decodeJSON(try MCPResponseFormatter.formatThread(inlineResp))
        let inlineMsgs = try XCTUnwrap(inlineRoot["messages"] as? [[String: Any]])
        XCTAssertTrue((inlineMsgs[1]["body"] as? String)?.contains("Actually let's move to Monday.") == true)
        XCTAssertNil(inlineMsgs[1]["quotesTrimmed"])

        // 3. Chinese duplicate quote -> cleanly trimmed when matching prior message.
        let zh0 = MailMessage(
            id: "imap|INBOX|20", accountID: accountA, accountEmail: "alice@example.com", threadID: "t-zh",
            from: "alice@example.com", to: ["bob@example.com"], cc: [], bcc: [],
            subject: "发布确认", date: baseDate, body: "周五可以发布吗？", bodyHTML: nil,
            isUnread: false, labels: [], attachments: []
        )
        let zh1 = MailMessage(
            id: "imap|INBOX|21", accountID: accountA, accountEmail: "alice@example.com", threadID: "t-zh",
            from: "bob@example.com", to: ["alice@example.com"], cc: [], bcc: [],
            subject: "发布确认", date: baseDate.addingTimeInterval(60),
            body: "没问题，批准。\n\n在 2026年12月28日，Alice 写道：\n> 周五可以发布吗？",
            bodyHTML: nil, isUnread: true, labels: [], attachments: []
        )
        let zhResp = LocalThreadResponse(
            account: "alice@example.com", accountID: accountA.uuidString, threadID: "t-zh",
            total: 2, returned: 2, hasOlder: false, nextCursor: nil,
            messages: [zh0, zh1], unavailable: [],
            freshness: condResp.freshness, note: ""
        )
        let zhRoot = try decodeJSON(try MCPResponseFormatter.formatThread(zhResp))
        let zhMsgs = try XCTUnwrap(zhRoot["messages"] as? [[String: Any]])
        XCTAssertEqual(zhMsgs[1]["body"] as? String, "没问题，批准。")
        XCTAssertEqual(zhMsgs[1]["quotesTrimmed"] as? Bool, true)
    }

    func testFormatSearchKeepsStaleZeroMatchAccountsDirectlyAddressable() throws {
        let fresh = MailboxFreshness(syncedAt: baseDate, syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true)
        let stale = MailboxFreshness(syncedAt: baseDate.addingTimeInterval(-5 * 86400), syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true)

        var reports: [LocalAccountReport] = [
            LocalAccountReport(account: "stale@example.com", accountID: accountB.uuidString, status: MailSearchStatus.noMatches, total: 0, complete: true, incompleteFolders: nil, freshness: stale)
        ]
        for i in 0..<5 {
            reports.append(LocalAccountReport(
                account: "fresh\(i)@example.com", accountID: UUID().uuidString,
                status: MailSearchStatus.noMatches, total: 0, complete: true, incompleteFolders: nil, freshness: fresh
            ))
        }
        let searchResp = LocalSearchResponse(
            status: MailSearchStatus.noMatches, query: "today", mailbox: "everywhere",
            total: 0, returned: 0, limit: 20, hasMore: false, nextCursor: nil,
            accounts: reports, messages: [], note: "No matches."
        )
        let root = try decodeJSON(try MCPResponseFormatter.formatSearch(searchResp))
        let shown = try XCTUnwrap(root["accounts"] as? [[String: Any]])
        XCTAssertEqual(shown.count, 1, "stale zero-match account stays expanded")
        XCTAssertEqual(shown[0]["account"] as? String, "stale@example.com")
        let other = try XCTUnwrap(root["otherAccounts"] as? [String: Any])
        XCTAssertEqual(other["count"] as? Int, 5)
    }

    func testFreshSinceAbsoluteOffsetsFractionalSecondsExactBoundaryAndValidation() throws {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let fixtureTimes: [(email: String, ts: String)] = [
            ("a@example.com", "2026-06-15T23:15:00Z"),
            ("b@example.com", "2026-06-15T23:45:00Z"),
            ("c@example.com", "2026-06-16T00:20:00Z"),
            ("d@example.com", "2026-06-16T01:05:00Z"),
            ("e@example.com", "2026-06-16T01:13:00Z")
        ]
        let reports = fixtureTimes.map { item -> LocalAccountReport in
            let synced = try! XCTUnwrap(iso.date(from: item.ts))
            let fresh = MailboxFreshness(
                syncedAt: synced, syncState: "idle", syncProgress: nil,
                syncIssue: nil, syncOption: "everything", bodiesSearchable: true
            )
            return LocalAccountReport(
                account: item.email, accountID: UUID().uuidString,
                status: MailSearchStatus.noMatches, total: 0, complete: true,
                incompleteFolders: nil, freshness: fresh
            )
        }
        let response = LocalSearchResponse(
            status: MailSearchStatus.noMatches, query: "subject:notfound", mailbox: "everywhere",
            total: 0, returned: 0, limit: 3, hasMore: false, nextCursor: nil,
            accounts: reports, messages: [], note: "No matches."
        )

        func runCutoff(_ raw: String) throws -> (expanded: [String], folded: Int) {
            let cutoff = try MailMCPTools.parseFreshSince(raw)
            let root = try decodeJSON(try MCPResponseFormatter.formatSearch(response, freshSince: cutoff))
            let expanded = (root["accounts"] as? [[String: Any]] ?? []).compactMap { $0["account"] as? String }
            let folded = (root["otherAccounts"] as? [String: Any])?["count"] as? Int ?? 0
            return (expanded, folded)
        }

        // 01:00:00Z -> d & e fold (2 folded), a/b/c stay expanded.
        let r1 = try runCutoff("2026-06-16T01:00:00Z")
        XCTAssertEqual(r1.folded, 2)
        XCTAssertEqual(r1.expanded, ["a@example.com", "b@example.com", "c@example.com"])

        // 01:10:00Z -> only e folds (1 folded).
        let r2 = try runCutoff("2026-06-16T01:10:00Z")
        XCTAssertEqual(r2.folded, 1)
        XCTAssertEqual(r2.expanded, ["a@example.com", "b@example.com", "c@example.com", "d@example.com"])

        // 2026-06-15T17:10:00-08:00 is the exact same instant as 2026-06-16T01:10:00Z -> identical membership!
        let r3 = try runCutoff("2026-06-15T17:10:00-08:00")
        XCTAssertEqual(r3.folded, r2.folded)
        XCTAssertEqual(r3.expanded, r2.expanded)

        // 01:15:00Z and 01:45:00.000Z -> 0 folded (all 5 expanded).
        let r4 = try runCutoff("2026-06-16T01:15:00Z")
        XCTAssertEqual(r4.folded, 0)
        XCTAssertEqual(r4.expanded.count, 5)
        let r5 = try runCutoff("2026-06-16T01:45:00.000Z")
        XCTAssertEqual(r5.folded, 0)
        XCTAssertEqual(r5.expanded.count, 5)

        // Exact boundary 01:13:00Z -> e synced exactly at cutoff remains eligible to fold.
        let rExact = try runCutoff("2026-06-16T01:13:00Z")
        XCTAssertEqual(rExact.folded, 1)
        XCTAssertEqual(rExact.expanded, ["a@example.com", "b@example.com", "c@example.com", "d@example.com"])

        // Exact calendar date YYYY-MM-DD (UTC midnight) still works.
        let rDateOnly = try runCutoff("2026-06-16")
        XCTAssertEqual(rDateOnly.folded, 3)
        XCTAssertEqual(rDateOnly.expanded, ["a@example.com", "b@example.com"])

        // Relative duration works accurately against reference `now`.
        let now = try XCTUnwrap(iso.date(from: "2026-06-16T01:20:00Z"))
        let relCutoff = try MailMCPTools.parseFreshSince("10m", now: now)
        XCTAssertEqual(relCutoff, try XCTUnwrap(iso.date(from: "2026-06-16T01:10:00Z")))

        // Malformed values must throw an invalidInput validation error (not silently fall back).
        XCTAssertThrowsError(try MailMCPTools.parseFreshSince("bad-time"))
        XCTAssertThrowsError(try MailMCPTools.parseFreshSince("2026-06-16 invalid"))
        XCTAssertThrowsError(try MailMCPTools.parseFreshSince("0h"))
    }

    func testFormatSearchRespectsGlobalAmbiguousEmailsOutsideSearchSubset() throws {
        let fresh = MailboxFreshness(syncedAt: baseDate, syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "everything", bodiesSearchable: true)
        let reports = [
            LocalAccountReport(account: "shared@example.com", accountID: accountA.uuidString, status: MailSearchStatus.ok, total: 1, complete: true, incompleteFolders: nil, freshness: fresh),
            LocalAccountReport(account: "other@example.com", accountID: accountB.uuidString, status: MailSearchStatus.noMatches, total: 0, complete: true, incompleteFolders: nil, freshness: fresh)
        ]
        let summary = MailSummary(
            id: "imap|INBOX|1", accountID: accountA, accountEmail: "shared@example.com",
            from: "x@example.com", to: [], subject: "Hi", date: baseDate, snippet: "Hello", isUnread: false, labels: []
        )
        let response = LocalSearchResponse(
            status: MailSearchStatus.ok, query: "", mailbox: "everywhere", total: 1, returned: 1, limit: 20,
            hasMore: false, nextCursor: nil, accounts: reports, messages: [summary], note: ""
        )
        let root = try decodeJSON(try MCPResponseFormatter.formatSearch(response, ambiguousEmails: ["shared@example.com"]))
        let accounts = try XCTUnwrap(root["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts[0]["accountID"] as? String, accountA.uuidString)
        let msgs = try XCTUnwrap(root["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs[0]["accountID"] as? String, accountA.uuidString, "global cross-vault collision keeps UUID on message")
    }

    func testFormatDigestEmitsAgingUnreadExtraWhenOutsideNeedsReply() throws {
        let recent = MailSummary(
            id: "imap|INBOX|1", accountID: accountA, accountEmail: "alice@example.com",
            from: "a@example.com", to: [], subject: "Recent", date: baseDate, snippet: "Hi", isUnread: true, labels: []
        )
        let outsideAging = MailSummary(
            id: "imap|INBOX|99", accountID: accountA, accountEmail: "alice@example.com",
            from: "b@example.com", to: [], subject: "Old outside cap", date: baseDate.addingTimeInterval(-14 * 86400),
            snippet: "Old", isUnread: true, labels: []
        )
        let digest = InboxDigest(
            account: "alice@example.com", inboxTotal: 50, inboxUnread: 20, snoozed: 0,
            needsReply: [recent], agingUnread: [outsideAging], topSenders: [], note: "", freshness: nil
        )
        let root = try decodeJSON(try MCPResponseFormatter.formatDigest(digest, accountID: accountA))
        XCTAssertNil(root["agingUnreadIDs"], "must not emit dangling ID absent from needsReply")
        let extra = try XCTUnwrap(root["agingUnreadExtra"] as? [[String: Any]])
        XCTAssertEqual(extra.count, 1)
        XCTAssertEqual(extra[0]["id"] as? String, "imap|INBOX|99")
        XCTAssertNotNil(extra[0]["link"])
    }

    func testStubPlainTextFallsBackToHTMLMarkdownLite() throws {
        let html = """
        <html><body>
        <p>Your verification code is 849201.</p>
        <p>Click below to verify your account and continue signing in to Example Cloud.</p>
        <p><a href="https://auth.example.com/verify?token=abc">Verify Email</a></p>
        </body></html>
        """
        let stub = "Please view this email in an HTML-compatible email client."
        let extracted = MCPHTMLContent.extract(body: stub, html: html)
        XCTAssertTrue(extracted.body.contains("849201"))
        XCTAssertTrue(extracted.body.contains("[Verify Email](https://auth.example.com/verify?token=abc)"))
    }

    func testRealPlainTextWithoutURLsGetsCompactSupplementaryLinks() throws {
        let plain = "Hi Alice,\n\nYour contract is ready to review and sign before Friday.\n\nThanks,\nBob"
        let html = """
        <html><body>
        <p>Hi Alice, your contract is ready to review and sign before Friday.</p>
        <p><a href="https://sign.example.com/doc/42">Review and Sign</a></p>
        <p><a href="https://sign.example.com/unsubscribe">Unsubscribe</a></p>
        </body></html>
        """
        let msg = MailMessage(
            id: "imap|INBOX|55", accountID: accountA, accountEmail: "alice@example.com",
            from: "bob@example.com", to: ["alice@example.com"], cc: [], bcc: [],
            subject: "Contract ready", date: baseDate, body: plain, bodyHTML: html,
            isUnread: true, labels: [], attachments: []
        )
        let obj = try decodeJSON(try MCPResponseFormatter.formatMessage(msg, includeHTML: false))
        XCTAssertEqual(obj["body"] as? String, plain)
        let links = try XCTUnwrap(obj["links"] as? [[String: Any]])
        XCTAssertEqual(links.count, 2)
        XCTAssertEqual(links[0]["text"] as? String, "Review and Sign")
        XCTAssertEqual(links[0]["url"] as? String, "https://sign.example.com/doc/42")
        XCTAssertEqual(links[1]["text"] as? String, "Unsubscribe")
    }

    func testLinkHeavyMarketingHTMLRespectsInlineLinkCapAndSkipsLongTrackers() throws {
        var anchors = ""
        for i in 1...30 {
            let longToken = String(repeating: "x", count: 380)
            anchors += "<p><a href=\"https://track.example.com/click/\(i)?t=\(longToken)\">Deal \(i)</a></p>\n"
        }
        anchors += "<p><a href=\"https://shop.example.com/sale\">Short Sale Link</a></p>"
        let html = "<html><body>\(anchors)</body></html>"
        let md = MCPHTMLContent.markdownLite(fromHTML: html)
        XCTAssertTrue(md.contains("[Short Sale Link](https://shop.example.com/sale)"))
        XCTAssertTrue(md.contains("Deal 1"), "visible text preserved")
        XCTAssertFalse(md.contains("track.example.com/click/1"), "overlong marketing tracker URLs skipped in link-heavy mail")
    }
}
