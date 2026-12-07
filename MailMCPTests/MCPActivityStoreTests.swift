import XCTest
@testable import MailMCP

final class MCPActivityStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MailMCPActivityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    @MainActor
    func testCoalescesBurstIntoSingleRevisionAndPreservesNewestFirstOrder() {
        let historyURL = tempDir.appendingPathComponent("tool-history.json")
        let store = MCPActivityStore(
            historyURL: historyURL,
            coalesceInterval: 10.0,
            saveDebounceInterval: 10.0
        )
        store.configurePersistence(persist: false, limit: 500, loadExisting: false)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<80 {
            let record = MCPCallLog.makeRecord(
                agentName: "Cursor",
                tool: "search_messages",
                arguments: ["query": "order-\(index)", "account_id": "alice@example.com"],
                succeeded: index % 10 != 0,
                date: base.addingTimeInterval(Double(index))
            )
            store.enqueue(record)
        }

        // Still buffered before coalesce window fires
        XCTAssertEqual(store.historyRevision, 0)
        XCTAssertTrue(store.toolHistory.isEmpty)

        store.flushPendingUI()

        XCTAssertEqual(store.historyRevision, 1)
        XCTAssertEqual(store.toolHistory.count, 80)
        XCTAssertEqual(store.toolHistory.first?.date, base.addingTimeInterval(79))
        XCTAssertEqual(store.toolHistory.last?.date, base)
        XCTAssertEqual(store.lastActivity, base.addingTimeInterval(79))
        XCTAssertEqual(store.toolHistory.first?.mailboxTokens, ["alice@example.com"])
    }

    @MainActor
    func testPersistenceFlushAndLegacyBackwardCompatibility() throws {
        let historyURL = tempDir.appendingPathComponent("tool-history.json")
        // Write a legacy JSON record without `mailboxTokens`
        let legacyJSON = """
        [
          {
            "agentName": "Cursor",
            "argumentsJSON": "{\\n  \\"account_id\\" : \\"alice@example.com, bob@example.com\\"\\n}",
            "date": "2026-01-01T00:00:00Z",
            "id": "11111111-1111-1111-1111-111111111111",
            "succeeded": true,
            "tool": "search_messages"
          }
        ]
        """
        try Data(legacyJSON.utf8).write(to: historyURL)

        let loaded = ToolHistoryStore.load(from: historyURL)
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].mailboxTokens, ["alice@example.com", "bob@example.com"])

        let store = MCPActivityStore(
            historyURL: historyURL,
            coalesceInterval: 10.0,
            saveDebounceInterval: 10.0
        )
        store.configurePersistence(persist: true, limit: 50, loadExisting: false)
        for index in 0..<60 {
            store.enqueue(MCPCallLog.makeRecord(
                agentName: "Claude Code",
                tool: "list_accounts",
                arguments: [:],
                succeeded: true,
                date: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            ))
        }
        store.flushPendingSaveSync()

        XCTAssertEqual(store.toolHistory.count, 50)
        let persisted = ToolHistoryStore.load(from: historyURL)
        XCTAssertEqual(persisted.count, 50)

        // Turning persistence off deletes the file
        store.updatePersistence(persist: false, limit: 50)
        store.waitForDiskIO()
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyURL.path))
    }

    @MainActor
    func testAgentLifecycleAndConnectionSummary() {
        let store = MCPActivityStore(
            historyURL: tempDir.appendingPathComponent("tool-history.json"),
            coalesceInterval: 0,
            saveDebounceInterval: 10.0
        )
        XCTAssertEqual(store.connectionSummary(isUnlocked: false), "Unlock to serve agents")
        XCTAssertEqual(store.connectionSummary(isUnlocked: true), "No agent connected")

        let id1 = UUID()
        let id2 = UUID()
        store.agentDidConnect(id: id1)
        store.agentDidIdentify(id: id1, name: "Cursor", version: "1.0")
        XCTAssertEqual(store.agentCount, 1)
        XCTAssertEqual(store.agents.first?.displayName, "Cursor")
        XCTAssertEqual(store.connectionSummary(isUnlocked: false), "1 agent connected · vault locked")
        XCTAssertEqual(store.connectionSummary(isUnlocked: true), "1 agent connected")

        store.agentDidConnect(id: id2)
        XCTAssertEqual(store.agentCount, 2)
        XCTAssertEqual(store.connectionSummary(isUnlocked: true), "2 agents connected")

        store.agentDidDisconnect(id: id1)
        store.agentDidDisconnect(id: id2)
        XCTAssertEqual(store.agentCount, 0)
    }

    func testAggregateUsesPreExtractedMailboxTokensAndAccountLookup() {
        let accountID = UUID()
        let account = MailAccount(
            id: accountID,
            provider: .imap,
            email: "alice@example.com",
            displayName: "Work",
            oauth: nil,
            imap: nil
        )
        let rec1 = MCPCallLog.makeRecord(
            agentName: "Cursor",
            tool: "search_messages",
            arguments: ["account_id": accountID.uuidString],
            succeeded: true
        )
        let rec2 = MCPCallLog.makeRecord(
            agentName: "Cursor",
            tool: "get_message",
            arguments: ["account_ids": ["Work", "bob@example.com"]],
            succeeded: false
        )

        let stats = MCPCallLog.aggregate([rec1, rec2], accounts: [account])
        XCTAssertEqual(stats.total, 2)
        XCTAssertEqual(stats.failed, 1)
        XCTAssertEqual(stats.byMailbox.first(where: { $0.name == "alice@example.com" })?.count, 2)
        XCTAssertEqual(stats.byMailbox.first(where: { $0.name == "bob@example.com" })?.count, 1)
    }

    func testMailboxFreshnessHydratesSyncedAtOffMainActor() {
        let cacheDir = tempDir.appendingPathComponent("cache", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: cacheDir)
        let accountID = UUID()
        let syncedAt = Date(timeIntervalSince1970: 1_700_001_234)
        store.saveAccountWatermark(accountID: accountID, watermark: "wm-1", checkedAt: syncedAt, syncedAt: syncedAt)

        let snapshot = MailboxFreshness(
            syncedAt: nil,
            syncState: "idle",
            syncProgress: nil,
            syncIssue: nil,
            syncOption: AccountSyncScope.noAttachments.rawValue,
            bodiesSearchable: true
        )
        let hydrated = snapshot.withSyncedAt(accountID: accountID, store: store)
        XCTAssertNotNil(hydrated.syncedAt)
        XCTAssertEqual(hydrated.syncedAt!.timeIntervalSince1970, syncedAt.timeIntervalSince1970, accuracy: 1.0)
        XCTAssertEqual(hydrated.syncState, "idle")
        store.close()
    }

    func testSearchPageLateLookupDedupesCopiesAndPaginatesExactTotal() throws {
        let cacheDir = tempDir.appendingPathComponent("search-cache", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: cacheDir)
        defer { store.close() }

        let accountID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        // Two copies of the same message: All Mail inserted first, INBOX inserted second.
        // INBOX (copy_rank 0) must win over All Mail (copy_rank 1).
        let allMailCopy = MailSummary(
            id: "imap|[Gmail]/All Mail|10",
            accountID: accountID,
            accountEmail: "alice@example.com",
            threadID: "t-1",
            from: "bob@example.com",
            to: ["alice@example.com"],
            subject: "Quarterly invoice",
            date: baseDate.addingTimeInterval(100),
            snippet: "All Mail copy",
            isUnread: true,
            labels: [],
            mailbox: "[Gmail]/All Mail",
            mailboxKind: "all",
            rfcMessageID: "<m1@example.com>"
        )
        let inboxCopy = MailSummary(
            id: "imap|INBOX|10",
            accountID: accountID,
            accountEmail: "alice@example.com",
            threadID: "t-1",
            from: "bob@example.com",
            to: ["alice@example.com"],
            subject: "Quarterly invoice",
            date: baseDate.addingTimeInterval(100),
            snippet: "Inbox copy",
            isUnread: true,
            labels: [],
            mailbox: "INBOX",
            mailboxKind: "inbox",
            rfcMessageID: "<m1@example.com>"
        )
        // Two distinct messages sharing the exact same timestamp to verify rowid tie-breaking across pages.
        let tie1 = MailSummary(
            id: "imap|INBOX|11",
            accountID: accountID,
            accountEmail: "alice@example.com",
            threadID: "t-2",
            from: "carol@example.com",
            to: ["alice@example.com"],
            subject: "Invoice tie A",
            date: baseDate.addingTimeInterval(50),
            snippet: "Tie A",
            isUnread: false,
            labels: [],
            mailbox: "INBOX",
            mailboxKind: "inbox",
            rfcMessageID: "<m2@example.com>"
        )
        let tie2 = MailSummary(
            id: "imap|INBOX|12",
            accountID: accountID,
            accountEmail: "alice@example.com",
            threadID: "t-3",
            from: "dave@example.com",
            to: ["alice@example.com"],
            subject: "Invoice tie B",
            date: baseDate.addingTimeInterval(50),
            snippet: "Tie B",
            isUnread: false,
            labels: [],
            mailbox: "INBOX",
            mailboxKind: "inbox",
            rfcMessageID: "<m3@example.com>"
        )
        store.saveSummaries([allMailCopy, inboxCopy, tie1, tie2])

        let query = try MailQuery.parse("invoice")
        let page1 = store.searchPage(
            accountID: accountID,
            mailboxes: nil,
            query: query,
            after: nil,
            before: nil,
            startingAfter: nil,
            limit: 2
        )
        XCTAssertEqual(page1.total, 3)
        XCTAssertEqual(page1.hits.count, 2)
        XCTAssertEqual(page1.hits[0].summary.id, inboxCopy.id)
        XCTAssertEqual(page1.hits[1].summary.id, tie2.id)

        let page2 = store.searchPage(
            accountID: accountID,
            mailboxes: nil,
            query: query,
            after: nil,
            before: nil,
            startingAfter: page1.hits.last?.position,
            limit: 2
        )
        XCTAssertEqual(page2.total, 3)
        XCTAssertEqual(page2.hits.count, 1)
        XCTAssertEqual(page2.hits[0].summary.id, tie1.id)
    }

    func testInteractiveAndBackgroundReadLanesRunConcurrently() throws {
        let cacheDir = tempDir.appendingPathComponent("lanes-cache", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: cacheDir)
        defer { store.close() }

        let accountID = UUID()
        let summary = MailSummary(
            id: "imap|INBOX|1",
            accountID: accountID,
            accountEmail: "alice@example.com",
            threadID: "t-1",
            from: "bob@example.com",
            to: ["alice@example.com"],
            subject: "Lane isolation check",
            date: Date(timeIntervalSince1970: 1_700_000_123),
            snippet: "Body snippet",
            isUnread: true,
            labels: [],
            mailbox: "INBOX",
            mailboxKind: "inbox",
            rfcMessageID: "<lane@example.com>"
        )
        store.saveSummaries([summary])
        let query = try MailQuery.parse("isolation")

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.lanes", attributes: .concurrent)
        let lock = NSLock()
        var failures = 0

        for idx in 0..<24 {
            group.enter()
            queue.async {
                defer { group.leave() }
                let lane: MailboxCacheStore.ReadLane = idx % 3 == 0 ? .interactive : .background
                let page = MailboxCacheStore.$currentReadLane.withValue(lane) {
                    store.searchPage(
                        accountID: accountID,
                        mailboxes: nil,
                        query: query,
                        after: nil,
                        before: nil,
                        startingAfter: nil,
                        limit: 10
                    )
                }
                if page.total != 1 || page.hits.first?.summary.id != summary.id {
                    lock.lock()
                    failures += 1
                    lock.unlock()
                }
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(failures, 0)
    }

    func testBatchedDowngradeFullToTextAndHeadersPreservesAndClearsIndex() throws {
        let cacheDir = tempDir.appendingPathComponent("downgrade-cache", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: cacheDir)
        defer { store.close() }

        let accountID = UUID()
        let account = MailAccount(
            id: accountID,
            provider: .imap,
            email: "alice@example.com",
            displayName: "Work",
            oauth: nil,
            imap: nil
        )
        let padding = String(repeating: "summary text ", count: 30)
        let rawWithAttachment = Data(
            """
            From: bob@example.com
            To: alice@example.com
            Subject: Quarterly report
            Date: Thu, 01 Jan 2026 00:00:00 +0000
            Message-ID: <rep1@example.com>
            MIME-Version: 1.0
            Content-Type: multipart/mixed; boundary="b1"

            --b1
            Content-Type: text/plain; charset=utf-8

            \(padding)UniqueBodyTokenAlpha inside report body.
            --b1
            Content-Type: application/pdf; name="report.pdf"
            Content-Disposition: attachment; filename="report.pdf"
            Content-Transfer-Encoding: base64

            JVBERi0xLjQK
            --b1--
            """.replacingOccurrences(of: "\n", with: "\r\n").utf8
        )
        let summary = MailSummary(
            id: "imap|INBOX|100",
            accountID: accountID,
            accountEmail: "alice@example.com",
            threadID: "<rep1@example.com>",
            from: "bob@example.com",
            to: ["alice@example.com"],
            subject: "Quarterly report",
            date: Date(timeIntervalSince1970: 1_767_225_600),
            snippet: "",
            isUnread: false,
            labels: [],
            mailbox: "INBOX",
            mailboxKind: "inbox",
            rfcMessageID: "<rep1@example.com>"
        )
        let contentKey = MailboxCacheStore.contentKey(rfcMessageID: summary.rfcMessageID, fallback: summary.id)
        let pinnedKey = "id:pinned-1"
        store.saveSummaries([summary])
        XCTAssertTrue(store.saveContent(accountID: accountID, contentKey: contentKey, eml: rawWithAttachment, level: .full, rawSize: rawWithAttachment.count, pinned: false))
        XCTAssertTrue(store.saveContent(accountID: accountID, contentKey: pinnedKey, eml: rawWithAttachment, level: .full, rawSize: rawWithAttachment.count, pinned: true))
        XCTAssertEqual(store.storedLevel(accountID: accountID, contentKey: contentKey), .full)
        XCTAssertEqual(Set(store.contentsWithStoredAttachments(accountID: accountID).map(\.contentKey)), [contentKey, pinnedKey])

        // Downgrade .full -> .text: unpinned attachment bytes stripped, body remains searchable in FTS; pinned stays .full.
        let toTextContext = MirrorContext(account: account, level: .text, store: store, bandwidthCapBytes: 100_000_000)
        MailMirror.downgrade(toTextContext)
        XCTAssertEqual(store.storedLevel(accountID: accountID, contentKey: contentKey), .text)
        XCTAssertEqual(store.storedLevel(accountID: accountID, contentKey: pinnedKey), .full)
        XCTAssertEqual(Set(store.contentsWithStoredAttachments(accountID: accountID).map(\.contentKey)), [pinnedKey])
        let bodyHitsAfterText = store.searchPage(
            accountID: accountID,
            mailboxes: nil,
            query: try MailQuery.parse("UniqueBodyTokenAlpha"),
            after: nil,
            before: nil,
            startingAfter: nil,
            limit: 10
        )
        XCTAssertEqual(bodyHitsAfterText.total, 1)

        // Downgrade .text -> .headers: body removed from FTS, subject still searchable; pinned stays .full.
        let toHeadersContext = MirrorContext(account: account, level: .headers, store: store, bandwidthCapBytes: 100_000_000)
        MailMirror.downgrade(toHeadersContext)
        XCTAssertEqual(store.storedLevel(accountID: accountID, contentKey: contentKey), .headers)
        XCTAssertEqual(store.storedLevel(accountID: accountID, contentKey: pinnedKey), .full)
        let bodyHitsAfterHeaders = store.searchPage(
            accountID: accountID,
            mailboxes: nil,
            query: try MailQuery.parse("UniqueBodyTokenAlpha"),
            after: nil,
            before: nil,
            startingAfter: nil,
            limit: 10
        )
        XCTAssertEqual(bodyHitsAfterHeaders.total, 0)
        let subjectHitsAfterHeaders = store.searchPage(
            accountID: accountID,
            mailboxes: nil,
            query: try MailQuery.parse("Quarterly"),
            after: nil,
            before: nil,
            startingAfter: nil,
            limit: 10
        )
        XCTAssertEqual(subjectHitsAfterHeaders.total, 1)
    }

    func testContentsAboveExcludingPreventsRetryLoop() {
        let cacheDir = tempDir.appendingPathComponent("exclude-cache", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: cacheDir)
        defer { store.close() }

        let accountID = UUID()
        let key1 = "id:msg-1"
        let key2 = "id:msg-2"
        store.saveContent(accountID: accountID, contentKey: key1, eml: Data("Subject: A\r\n\r\nBody A".utf8), level: .full)
        store.saveContent(accountID: accountID, contentKey: key2, eml: Data("Subject: B\r\n\r\nBody B".utf8), level: .full)

        let first = store.contentsAbove(accountID: accountID, level: .text, limit: 1, excluding: [])
        XCTAssertEqual(first.count, 1)
        let second = store.contentsAbove(accountID: accountID, level: .text, limit: 10, excluding: Set(first.map(\.contentKey)))
        XCTAssertEqual(second.count, 1)
        let none = store.contentsAbove(accountID: accountID, level: .text, limit: 10, excluding: [key1, key2])
        XCTAssertTrue(none.isEmpty)
    }
}
