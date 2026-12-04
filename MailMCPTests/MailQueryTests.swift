import SQLite3
import XCTest
@testable import MailMCP

final class MailQueryTests: XCTestCase {
    func testOperatorsGroupsNegationAndScope() throws {
        let query = try MailQuery.parse(#"from:(alice OR bob) -from:noreply invoice OR receipt -in:trash in:spam "order 12""#)
        XCTAssertEqual(query.mailboxes, ["spam"])
        XCTAssertEqual(query.clauses, [
            [.init(atom: .from("alice")), .init(atom: .from("bob"))],
            [.init(atom: .from("noreply"), negated: true)],
            [.init(atom: .text("invoice")), .init(atom: .text("receipt"))],
            [.init(atom: .label("trash"), negated: true)],
            [.init(atom: .text("order 12"))],
        ])
        XCTAssertEqual(
            try MailQuery.parse("-(lunch dinner) is:read has:nouserlabels").clauses,
            [
                [.init(atom: .text("lunch"), negated: true)],
                [.init(atom: .text("dinner"), negated: true)],
                [.init(atom: .unread, negated: true)],
                [.init(atom: .userLabels, negated: true)],
            ]
        )
        XCTAssertEqual(try MailQuery.parse("in:anywhere in:starred").mailboxes, ["everywhere"])
        XCTAssertEqual(try MailQuery.parse("larger:5M smaller:100k").clauses, [[.init(atom: .larger(5 * 1024 * 1024))], [.init(atom: .smaller(100 * 1024))]])
        XCTAssertEqual(try MailQuery.parse("re: http://x.example").clauses, [[.init(atom: .text("re:"))], [.init(atom: .text("http://x.example"))]])
    }

    func testUnsupportedOperatorsAreErrorsOnlyWhenStrict() {
        for query in ["category:promotions", "is:important", "has:drive", "list:dev@example.com", "a AROUND 3 b", "larger:huge", "older_than:soon"] {
            XCTAssertThrowsError(try MailQuery.parse(query), query)
        }
        XCTAssertEqual(MailQuery.lenient("category:promotions sale").clauses, [[.init(atom: .text("category:promotions"))], [.init(atom: .text("sale"))]])
    }

    func testDatesAndAges() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(MailQuery.ago("2d", now: now), now.addingTimeInterval(-2 * 86400))
        XCTAssertEqual(MailQuery.ago("3h", now: now), now.addingTimeInterval(-3 * 3600))
        XCTAssertNil(MailQuery.ago("3x", now: now))
        XCTAssertEqual(MailQuery.date("1388552400"), Date(timeIntervalSince1970: 1_388_552_400))
        XCTAssertEqual(MailQuery.date("2026/03/01"), MailSearchQuery.parseDate("2026-03-01"))
        XCTAssertEqual(MailQuery.labelForm("Work/Acme Corp"), "work-acme-corp")
        XCTAssertEqual(SearchSegmenter.segmented("iPhone发票"), "iPhone 发  票 ")
    }

    func testOperatorsMatchStoredMail() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MailQueryTests-\(UUID().uuidString)", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: dir)
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let account = MailAccount(provider: .imap, email: "me@example.com", syncScope: .noAttachments)
        let mock = MockMailProvider()
        mock.folders = ["INBOX", "Work/Acme", "Trash"].map { MailFolderCount(name: $0, messages: 1, unseen: 0, selectable: true) }

        func summary(_ id: String, _ subject: String, from: String, unread: Bool = false, flags: [String] = []) -> MailSummary {
            MailSummary(
                id: id, accountID: account.id, accountEmail: account.email, from: from, to: [account.email],
                subject: subject, date: Date(timeIntervalSince1970: 1_790_000_000 + Double(id)!), snippet: subject,
                isUnread: unread, labels: flags, mailbox: "INBOX", mailboxKind: "inbox"
            )
        }
        mock.store(summary("1", "Invoice March", from: "Alice <alice@example.com>", unread: true, flags: [#"\Flagged"#]), mailbox: "INBOX", body: "Please pay.")
        mock.attachments["1"] = ("invoice-march.pdf", 40_000)
        mock.store(summary("2", "Weekend plans", from: "Bob <bob@example.com>"), mailbox: "INBOX", body: "我们明天去吃火锅吧")
        mock.store(summary("3", "Contract draft", from: "noreply@example.com"), mailbox: "INBOX", body: "Signed copy.")
        mock.store(summary("3", "Contract draft", from: "noreply@example.com"), mailbox: "Work/Acme", body: "Signed copy.")
        mock.store(summary("4", "Old invoice", from: "Alice <alice@example.com>"), mailbox: "Trash", body: "Paid already.")
        await MailboxSyncCoordinator().syncNow(account: account, provider: mock, policy: .default, store: store)

        func subjects(_ text: String) throws -> Set<String> {
            let page = store.searchPage(
                accountID: account.id, mailboxes: ["INBOX", "Work/Acme", "Trash"], query: try MailQuery.parse(text),
                after: nil, before: nil, startingAfter: nil, limit: 50
            )
            XCTAssertEqual(page.total, page.hits.count, text)
            return Set(page.hits.map(\.summary.subject))
        }
        XCTAssertEqual(try subjects("has:attachment"), ["Invoice March"])
        XCTAssertEqual(try subjects("filename:pdf"), ["Invoice March"])
        XCTAssertEqual(try subjects("larger:20K"), ["Invoice March"])
        XCTAssertEqual(try subjects("smaller:20K"), ["Weekend plans", "Contract draft", "Old invoice"])
        XCTAssertEqual(try subjects("is:starred"), ["Invoice March"])
        XCTAssertEqual(try subjects("is:unread"), ["Invoice March"])
        XCTAssertEqual(try subjects("from:(alice OR bob)"), ["Invoice March", "Weekend plans", "Old invoice"])
        XCTAssertEqual(try subjects("-from:alice"), ["Weekend plans", "Contract draft"])
        XCTAssertEqual(try subjects("to:me"), ["Invoice March", "Weekend plans", "Contract draft", "Old invoice"])
        XCTAssertEqual(try subjects("label:work-acme"), ["Contract draft"])
        XCTAssertEqual(try subjects("label:acme"), ["Contract draft"])
        XCTAssertEqual(try subjects("has:userlabels"), ["Contract draft"])
        XCTAssertEqual(try subjects("invoice -in:trash"), ["Invoice March"])
        XCTAssertEqual(try subjects("invoice OR has:attachment -label:inbox"), ["Old invoice"])
        XCTAssertEqual(try subjects("火锅"), ["Weekend plans"])
        XCTAssertEqual(try subjects("明天 火锅"), ["Weekend plans"])
        XCTAssertEqual(try subjects("锅火"), [])
        XCTAssertEqual(try subjects("-火锅 newer_than:100y"), ["Invoice March", "Contract draft", "Old invoice"])
    }

    func testTagsFollowCopiesConversationsAndSurviveRemoval() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MailTags-\(UUID().uuidString)", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: dir)
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let account = MailAccount(provider: .imap, email: "tags@example.com")
        func message(_ id: String, folder: String = "INBOX", rfc: String, thread: String, subject: String, at offset: Double) -> MailSummary {
            MailSummary(
                id: "imap|\(folder)|\(id)", accountID: account.id, accountEmail: account.email, threadID: thread,
                from: "a@example.com", to: [account.email], subject: subject,
                date: Date(timeIntervalSince1970: 1_790_000_000 + offset), snippet: subject, isUnread: false, labels: [],
                mailbox: folder, mailboxKind: MailboxMatcher.kind(ofName: folder).rawValue, rfcMessageID: rfc
            )
        }
        store.saveSummaries([
            message("1", rfc: "<a@x>", thread: "<a@x>", subject: "Trip plan", at: 1),
            message("1", folder: "All Mail", rfc: "<a@x>", thread: "<a@x>", subject: "Trip plan", at: 1),
            message("2", rfc: "<b@x>", thread: "<a@x>", subject: "Re: Trip plan", at: 2),
            message("3", rfc: "<c@x>", thread: "<c@x>", subject: "Receipt", at: 3),
        ])
        func subjects(_ query: String) throws -> [String] {
            store.searchPage(accountID: account.id, mailboxes: nil, query: try MailQuery.parse(query), after: nil, before: nil, startingAfter: nil, limit: 20)
                .hits.map(\.summary.subject)
        }

        let threadChange = store.applyTags(accountID: account.id, messageIDs: [], threadIDs: ["<a@x>"], add: ["Travel/2026"], remove: [], source: "agent")
        XCTAssertEqual(threadChange.conversations, 1)
        store.applyTags(accountID: account.id, messageIDs: ["imap|INBOX|3", "imap|INBOX|99"], threadIDs: [], add: ["receipts"], remove: [], color: .green, source: "user")
        XCTAssertEqual(try subjects("tag:travel"), ["Re: Trip plan", "Trip plan"], "nested tags match their parent; copies count once")
        XCTAssertEqual(try subjects("tag:TRAVEL/2026"), ["Re: Trip plan", "Trip plan"])
        XCTAssertEqual(try subjects("-tag:travel"), ["Receipt"])
        XCTAssertEqual(store.tagsByMessage(accountID: account.id, ids: ["imap|All Mail|1"])["imap|All Mail|1"], ["Travel/2026"])
        XCTAssertEqual(store.tagList().map(\.name), ["receipts", "Travel/2026"])
        XCTAssertEqual(store.tagList().first?.color, .green)

        store.saveSummaries([message("4", rfc: "<d@x>", thread: "<b@x>", subject: "Re: Re: Trip plan", at: 4)])
        XCTAssertEqual(try subjects("tag:travel"), ["Re: Re: Trip plan", "Re: Trip plan", "Trip plan"], "later replies inherit the conversation's tag")

        store.applyTags(accountID: account.id, messageIDs: ["imap|INBOX|2"], threadIDs: [], add: [], remove: ["travel/2026"], source: "user")
        XCTAssertEqual(try subjects("tag:travel"), [], "untagging a message clears its conversation's tag")

        store.deleteRows(accountID: account.id, ids: ["imap|INBOX|3"])
        XCTAssertEqual(store.tagList(accountID: account.id).first { $0.name == "receipts" }?.messages, 0, "a removed message's tag is kept but hidden")
        store.saveSummaries([message("3", rfc: "<c@x>", thread: "<c@x>", subject: "Receipt", at: 3)])
        XCTAssertEqual(try subjects("tag:receipts"), ["Receipt"])

        store.applyTags(accountID: account.id, messageIDs: ["imap|INBOX|1"], threadIDs: [], add: ["bills"], remove: [], source: "user")
        store.renameTag("receipts", to: "Bills")
        XCTAssertEqual(try subjects("tag:bills"), ["Receipt", "Trip plan"], "renaming onto an existing tag merges them")
        XCTAssertFalse(store.tagList().contains { $0.name == "receipts" })
        store.deleteTag("bills")
        XCTAssertEqual(try subjects("tag:bills"), [])
        XCTAssertThrowsError(try TagName.validated("  /  "))
        XCTAssertEqual(try TagName.validated(" Work /  Big   Client "), "Work/Big Client")
    }

    func testAccountsWithTagIncludeNestedTagsAndConversations() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MailTagAccounts-\(UUID().uuidString)", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: dir)
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let first = MailAccount(provider: .imap, email: "one@example.com")
        let second = MailAccount(provider: .imap, email: "two@example.com")
        let third = MailAccount(provider: .imap, email: "three@example.com")
        func message(_ account: MailAccount) -> MailSummary {
            MailSummary(
                id: "imap|INBOX|1", accountID: account.id, accountEmail: account.email, threadID: "<t@\(account.email)>",
                from: "a@example.com", to: [account.email], subject: "Hello", date: Date(timeIntervalSince1970: 1_790_000_000),
                snippet: "Hello", isUnread: false, labels: [], mailbox: "INBOX", mailboxKind: "inbox", rfcMessageID: "<t@\(account.email)>"
            )
        }
        store.saveSummaries([message(first), message(second), message(third)])
        store.applyTags(accountID: first.id, messageIDs: ["imap|INBOX|1"], threadIDs: [], add: ["Travel/2026"], remove: [], source: "user")
        store.applyTags(accountID: second.id, messageIDs: [], threadIDs: ["<t@two@example.com>"], add: ["travel"], remove: [], source: "user")
        store.applyTags(accountID: third.id, messageIDs: ["imap|INBOX|1"], threadIDs: [], add: ["travelling"], remove: [], source: "user")

        XCTAssertEqual(store.accountsWithTag("TRAVEL"), [first.id, second.id], "nested tags count; a longer name that only starts the same doesn't")
        XCTAssertEqual(store.accountsWithTag("travel/2026"), [first.id])
        store.deleteRows(accountID: first.id, ids: ["imap|INBOX|1"])
        XCTAssertEqual(store.accountsWithTag("travel/2026"), [], "a removed message's kept tag doesn't list its account")
    }

    func testIndexWrittenBeforeSegmentationIsRewrittenOnce() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MailQuerySegment-\(UUID().uuidString)", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: dir)
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let account = MailAccount(provider: .imap, email: "cjk@example.com")
        store.saveSummaries([MailSummary(
            id: "imap|INBOX|1", accountID: account.id, accountEmail: account.email, from: "a@example.com", to: [account.email],
            subject: "会议纪要", date: Date(), snippet: "", isUnread: false, labels: [], mailbox: "INBOX", mailboxKind: "inbox"
        )])
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(store.databaseURL.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE messages_fts SET subject = '会议纪要'; DELETE FROM index_meta;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        func hits() -> Int {
            store.searchPage(
                accountID: account.id, mailboxes: ["INBOX"], query: MailQuery.lenient("纪要"),
                after: nil, before: nil, startingAfter: nil, limit: 5
            ).hits.count
        }
        store.segmentSearchIndexIfNeeded()
        XCTAssertEqual(hits(), 1)
    }
}
