import XCTest
@testable import MailMCP

final class GlobalSearchTests: XCTestCase {
    private func makeFreshness(syncState: String = "idle", bodiesSearchable: Bool = true) -> MailboxFreshness {
        MailboxFreshness(
            syncedAt: Date(),
            syncState: syncState,
            syncProgress: nil,
            syncIssue: nil,
            syncOption: bodiesSearchable ? "noAttachments" : "headers",
            bodiesSearchable: bodiesSearchable
        )
    }

    func testCrossAccountSearchFiltersCountsAndPagination() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("GlobalSearch-\(UUID().uuidString)", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: dir)
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        let now = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_800_000_000)) ?? Date(timeIntervalSince1970: 1_800_000_000)
        let work = MailAccount(provider: .imap, email: "alex@work.example", displayName: "Work", syncScope: .noAttachments)
        let personal = MailAccount(provider: .imap, email: "alex@home.example", displayName: "Personal", syncScope: .noAttachments)

        let workMock = MockMailProvider()
        workMock.folders = ["INBOX", "Sent", "Vendors", "Trash"].map { MailFolderCount(name: $0, messages: 1, unseen: 0, selectable: true) }
        workMock.store(
            MailSummary(id: "w1", accountID: work.id, accountEmail: work.email, from: "Priya <priya@work.example>", to: [work.email], subject: "Q4 Invoice Approval", date: now.addingTimeInterval(-3600), snippet: "Please approve.", isUnread: true, labels: ["\\Flagged"], mailbox: "Vendors", mailboxKind: "other"),
            mailbox: "Vendors",
            body: "Attached Q4 invoice."
        )
        workMock.attachments["w1"] = ("q4-invoice.pdf", 24_000)
        workMock.store(
            MailSummary(id: "w2", accountID: work.id, accountEmail: work.email, from: work.email, to: ["team@work.example"], subject: "Re: Q4 Plan", date: now.addingTimeInterval(-2 * 86400), snippet: "Sent follow-up", isUnread: false, labels: [], mailbox: "Sent", mailboxKind: "sent"),
            mailbox: "Sent",
            body: "Sent follow-up."
        )
        workMock.store(
            MailSummary(id: "w3", accountID: work.id, accountEmail: work.email, from: "Promo <promo@spam.example>", to: [work.email], subject: "Deleted Invoice Offer", date: now.addingTimeInterval(-3 * 86400), snippet: "In trash", isUnread: false, labels: [], mailbox: "Trash", mailboxKind: "trash"),
            mailbox: "Trash",
            body: "Trash promo."
        )

        let personalMock = MockMailProvider()
        personalMock.folders = ["INBOX", "Travel", "Spam"].map { MailFolderCount(name: $0, messages: 1, unseen: 0, selectable: true) }
        personalMock.store(
            MailSummary(id: "p1", accountID: personal.id, accountEmail: personal.email, from: "Pacific Air <flights@air.example>", to: [personal.email], subject: "Tokyo Flight Receipt", date: now.addingTimeInterval(-5 * 86400), snippet: "Receipt", isUnread: true, labels: ["STARRED"], mailbox: "Travel", mailboxKind: "other"),
            mailbox: "Travel",
            body: "Flight itinerary for Tokyo."
        )
        personalMock.store(
            MailSummary(id: "p2", accountID: personal.id, accountEmail: personal.email, from: "Tax Office <cpa@tax.example>", to: [personal.email], subject: "Old 2024 Invoice", date: now.addingTimeInterval(-90 * 86400), snippet: "Archive tax", isUnread: false, labels: [], mailbox: "INBOX", mailboxKind: "inbox"),
            mailbox: "INBOX",
            body: "Older than 30 days."
        )
        personalMock.store(
            MailSummary(id: "p3", accountID: personal.id, accountEmail: personal.email, from: "Bot <bot@junk.example>", to: [personal.email], subject: "Spam Invoice Alert", date: now.addingTimeInterval(-4 * 86400), snippet: "Junk", isUnread: true, labels: [], mailbox: "Spam", mailboxKind: "spam"),
            mailbox: "Spam",
            body: "Fake invoice."
        )

        let coordinator = MailboxSyncCoordinator()
        await coordinator.syncNow(account: work, provider: workMock, policy: .default, store: store)
        await coordinator.syncNow(account: personal, provider: personalMock, policy: .default, store: store)

        let p1ID = MessageLocator.imap(folder: "Travel", uid: "p1").wire
        _ = store.applyTags(accountID: personal.id, messageIDs: [p1ID], threadIDs: [], add: ["Trip"], remove: [], source: "user")

        let inputs = [
            GlobalSearchAccountInput(account: work, freshness: makeFreshness()),
            GlobalSearchAccountInput(account: personal, freshness: makeFreshness())
        ]

        // 1. Default search excludes Spam & Trash across all accounts.
        let base = GlobalSearchEngine.search(accounts: inputs, criteria: GlobalSearchCriteria(), now: now, store: store)
        XCTAssertEqual(Set(base.hits.map(\.summary.subject)), ["Q4 Invoice Approval", "Re: Q4 Plan", "Tokyo Flight Receipt", "Old 2024 Invoice"])
        XCTAssertEqual(base.accountHitCounts[work.id], 2)
        XCTAssertEqual(base.accountHitCounts[personal.id], 2)
        XCTAssertEqual(base.totalMatching, 4)
        XCTAssertTrue(base.hits.first(where: { $0.summary.subject == "Q4 Invoice Approval" })?.hasAttachments == true)
        XCTAssertTrue(base.freshnessDetails.allSatisfy(\.complete))

        // 2. Junk scope: Include Spam & Trash, Only Spam & Trash (combined).
        var withJunk = GlobalSearchCriteria()
        withJunk.junkScope = .include
        let junkResult = GlobalSearchEngine.search(accounts: inputs, criteria: withJunk, now: now, store: store)
        XCTAssertEqual(junkResult.totalMatching, 6)

        var onlyJunk = GlobalSearchCriteria()
        onlyJunk.junkScope = .only
        let onlyJunkResult = GlobalSearchEngine.search(accounts: inputs, criteria: onlyJunk, now: now, store: store)
        XCTAssertEqual(Set(onlyJunkResult.hits.map(\.summary.subject)), ["Spam Invoice Alert", "Deleted Invoice Offer"])
        XCTAssertEqual(onlyJunkResult.totalMatching, 2)

        // 2b. Two-stage search: fast page (`includeCounts: false`) + async `computeCounts`.
        let fastPage = GlobalSearchEngine.search(accounts: inputs, criteria: GlobalSearchCriteria(), limit: 2, includeCounts: false, now: now, store: store)
        XCTAssertEqual(fastPage.hits.count, 2)
        XCTAssertFalse(fastPage.totalIsExact)
        XCTAssertTrue(fastPage.hasMore)
        let stage2 = GlobalSearchEngine.computeCounts(accounts: inputs, criteria: GlobalSearchCriteria(), now: now, store: store)
        XCTAssertEqual(stage2?.totalMatching, 4)
        XCTAssertEqual(stage2?.accountHitCounts[work.id], 2)
        XCTAssertEqual(stage2?.accountHitCounts[personal.id], 2)

        // 3. Selecting one account filters results but keeps live hit count badge for the other account.
        var workOnly = GlobalSearchCriteria(query: "invoice")
        workOnly.selectedAccountID = work.id
        let workOnlyResult = GlobalSearchEngine.search(accounts: inputs, criteria: workOnly, now: now, store: store)
        XCTAssertEqual(workOnlyResult.hits.map(\.summary.subject), ["Q4 Invoice Approval"])
        XCTAssertEqual(workOnlyResult.totalMatching, 1)
        XCTAssertEqual(workOnlyResult.accountHitCounts[work.id], 1)
        XCTAssertEqual(workOnlyResult.accountHitCounts[personal.id], 1) // "Old 2024 Invoice"

        // 4. Quick filters: unread, starred, attachment, sentOnly, tag.
        var starred = GlobalSearchCriteria()
        starred.starredOnly = true
        XCTAssertEqual(Set(GlobalSearchEngine.search(accounts: inputs, criteria: starred, now: now, store: store).hits.map(\.summary.subject)), ["Q4 Invoice Approval", "Tokyo Flight Receipt"])

        var attachments = GlobalSearchCriteria()
        attachments.hasAttachmentOnly = true
        XCTAssertEqual(GlobalSearchEngine.search(accounts: inputs, criteria: attachments, now: now, store: store).hits.map(\.summary.subject), ["Q4 Invoice Approval"])

        var sent = GlobalSearchCriteria()
        sent.sentOnly = true
        XCTAssertEqual(GlobalSearchEngine.search(accounts: inputs, criteria: sent, now: now, store: store).hits.map(\.summary.subject), ["Re: Q4 Plan"])

        var tagged = GlobalSearchCriteria()
        tagged.selectedTag = "Trip"
        XCTAssertEqual(GlobalSearchEngine.search(accounts: inputs, criteria: tagged, now: now, store: store).hits.map(\.summary.subject), ["Tokyo Flight Receipt"])

        // 5. Per-account custom folder selection (including selecting Trash explicitly or empty set).
        var customFolders = GlobalSearchCriteria()
        customFolders.accountFolders[work.id] = ["Trash"]
        customFolders.accountFolders[personal.id] = []
        let folderResult = GlobalSearchEngine.search(accounts: inputs, criteria: customFolders, now: now, store: store)
        XCTAssertEqual(folderResult.hits.map(\.summary.subject), ["Deleted Invoice Offer"])
        XCTAssertEqual(folderResult.accountHitCounts[work.id], 1)
        XCTAssertEqual(folderResult.accountHitCounts[personal.id], 0)

        // 6. Date range (preset and custom From/To).
        var recent30 = GlobalSearchCriteria()
        recent30.dateMode = .month
        let recent30Result = GlobalSearchEngine.search(accounts: inputs, criteria: recent30, now: now, store: store)
        XCTAssertFalse(recent30Result.hits.contains(where: { $0.summary.subject == "Old 2024 Invoice" }))
        XCTAssertEqual(recent30Result.totalMatching, 3)

        var customDate = GlobalSearchCriteria()
        customDate.dateMode = .custom
        customDate.useCustomFrom = true
        customDate.customFrom = now.addingTimeInterval(-6 * 86400)
        customDate.useCustomTo = true
        customDate.customTo = now.addingTimeInterval(-1 * 86400)
        let customDateResult = GlobalSearchEngine.search(accounts: inputs, criteria: customDate, now: now, store: store)
        XCTAssertEqual(Set(customDateResult.hits.map(\.summary.subject)), ["Re: Q4 Plan", "Tokyo Flight Receipt"])

        // 7. Cross-account cursor pagination returns every item newest-first without duplicates.
        let page1 = GlobalSearchEngine.search(accounts: inputs, criteria: GlobalSearchCriteria(), cursor: nil, limit: 2, now: now, store: store)
        XCTAssertEqual(page1.hits.count, 2)
        XCTAssertTrue(page1.hasMore)
        XCTAssertNotNil(page1.nextCursor)
        let page2 = GlobalSearchEngine.search(accounts: inputs, criteria: GlobalSearchCriteria(), cursor: page1.nextCursor, limit: 2, now: now, store: store)
        XCTAssertEqual(page2.hits.count, 2)
        XCTAssertFalse(page2.hasMore)
        let combined = (page1.hits + page2.hits).map(\.summary.subject)
        XCTAssertEqual(combined, ["Q4 Invoice Approval", "Re: Q4 Plan", "Tokyo Flight Receipt", "Old 2024 Invoice"])
    }

    func testStarAndUnstarPersistThroughCacheAndSearch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("StarTests-\(UUID().uuidString)", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: dir)
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        let account = MailAccount(provider: .gmail, email: "alex@example.com", syncScope: .noAttachments)
        let mock = MockMailProvider()
        mock.folders = [MailFolderCount(name: "INBOX", messages: 1, unseen: 0, selectable: true)]
        mock.store(
            MailSummary(id: "g1", accountID: account.id, accountEmail: account.email, from: "Alice <alice@example.com>", to: [account.email], subject: "Star Me", date: Date(), snippet: "Hello", isUnread: false, labels: ["INBOX"], mailbox: "INBOX", mailboxKind: "inbox"),
            mailbox: "INBOX",
            body: "Body text"
        )

        let coordinator = MailboxSyncCoordinator()
        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)

        let cached = CachedMailProvider(account: account, base: mock, policy: .default, store: store, coordinator: coordinator)
        let input = [GlobalSearchAccountInput(account: account, freshness: makeFreshness())]
        var starredCriteria = GlobalSearchCriteria()
        starredCriteria.starredOnly = true

        XCTAssertEqual(GlobalSearchEngine.search(accounts: input, criteria: starredCriteria, store: store).totalMatching, 0)

        let g1ID = MessageLocator.imap(folder: "INBOX", uid: "g1").wire
        try await cached.modify(id: g1ID, action: .star, label: nil)
        let afterStar = GlobalSearchEngine.search(accounts: input, criteria: starredCriteria, store: store)
        XCTAssertEqual(afterStar.totalMatching, 1)
        XCTAssertEqual(afterStar.hits.first?.summary.isStarred, true)

        try await cached.modify(id: g1ID, action: .unstar, label: nil)
        let afterUnstar = GlobalSearchEngine.search(accounts: input, criteria: starredCriteria, store: store)
        XCTAssertEqual(afterUnstar.totalMatching, 0)
    }

    func testSavedSearchStorePersistsPinsDeduplicatesAndTrims() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SavedSearchStore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("saved-searches.json")
        let persistence = SavedSearchStore(fileURL: file)

        let accountID = UUID()
        var c1 = GlobalSearchCriteria(query: "invoice")
        c1.selectedAccountID = accountID
        c1.accountFolders[accountID] = ["Inbox", "Billing"]
        c1.hasAttachmentOnly = true
        c1.dateMode = .custom
        c1.useCustomFrom = true
        c1.customFrom = Date(timeIntervalSince1970: 1_790_000_000)
        c1.useCustomTo = false

        var entries: [SavedSearchEntry] = []
        entries = SavedSearchStore.record(criteria: c1, in: entries, pinImmediately: true, maxRecents: 2)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries[0].isPinned)

        // Recording the exact same criteria (even with whitespace) deduplicates instead of duplicating.
        var c1Dup = c1
        c1Dup.query = "  invoice  "
        entries = SavedSearchStore.record(criteria: c1Dup, in: entries, pinImmediately: false, maxRecents: 2)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries[0].isPinned)

        // Rename pinned entry.
        entries = SavedSearchStore.rename(id: entries[0].id, newName: "Billing PDFs", in: entries)
        XCTAssertEqual(entries[0].displayTitle(accountNames: [accountID: "Work"]), "Billing PDFs")

        // Add 3 unpinned recents with maxRecents = 2 -> trims oldest unpinned, preserves pinned.
        for i in 1...3 {
            let c = GlobalSearchCriteria(query: "term-\(i)")
            entries = SavedSearchStore.record(
                criteria: c,
                in: entries,
                pinImmediately: false,
                maxRecents: 2,
                now: Date(timeIntervalSince1970: 1_800_000_000 + Double(i * 100))
            )
        }
        XCTAssertEqual(entries.filter(\.isPinned).count, 1)
        XCTAssertEqual(entries.filter { !$0.isPinned }.count, 2)
        XCTAssertEqual(Set(entries.filter { !$0.isPinned }.map(\.criteria.query)), ["term-2", "term-3"])

        // Round-trip save & load.
        persistence.save(entries)
        let loaded = persistence.load()
        XCTAssertEqual(loaded.count, 3)
        let pinned = loaded.first(where: \.isPinned)
        XCTAssertEqual(pinned?.customName, "Billing PDFs")
        XCTAssertEqual(pinned?.criteria.accountFolders[accountID], ["Inbox", "Billing"])
        XCTAssertEqual(pinned?.criteria.hasAttachmentOnly, true)

        // Clear recents keeps pinned searches intact.
        let cleared = SavedSearchStore.clearRecents(in: loaded)
        XCTAssertEqual(cleared.count, 1)
        XCTAssertTrue(cleared[0].isPinned)
    }
}
