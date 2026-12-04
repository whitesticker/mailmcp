import XCTest
@testable import MailMCP

final class MailSearchTests: XCTestCase {
    func testLocatorRoundTripForGmailSpamFolder() {
        let folder = "[Gmail]/Spam"
        let wire = MessageLocator.imap(folder: folder, uid: "99").wire
        let parsed = MessageLocator.parse(wire)
        XCTAssertEqual(parsed.imapFolder, folder)
        XCTAssertEqual(parsed.nativeID, "99")
        XCTAssertEqual(parsed.wire, wire)
    }

    func testLocatorMarksAllMailUIDOfUnopenableLabel() {
        let label = "(555)\u{00A0}010-0199"
        let wire = MessageLocator.imap(folder: label, uid: MessageLocator.allMailUIDPrefix + "4321").wire
        let parsed = MessageLocator.parse(wire)
        XCTAssertEqual(parsed.imapFolder, label)
        XCTAssertEqual(parsed.allMailUID, 4321)
        XCTAssertNil(UInt32(parsed.nativeID), "Never usable as a UID inside the label itself")
        XCTAssertNil(MessageLocator.imap(folder: label, uid: "4321").allMailUID)
    }

    func testLocatorKeepsProviderIds() {
        let parsed = MessageLocator.parse("18c2ab")
        XCTAssertEqual(parsed.wire, "18c2ab")
        XCTAssertNil(parsed.imapFolder)
    }

    func testPreviewDropsRepeatedSubject() {
        let subject = "Updates to Example App Terms of Service"
        XCTAssertEqual(MailDisplayFormat.preview(snippet: "Updates to Example App  Terms of Service", subject: subject), "")
        XCTAssertEqual(MailDisplayFormat.preview(snippet: "updates to example app terms of service — On November 5, we’re making changes!", subject: subject), "On November 5, we’re making changes!")
        XCTAssertEqual(MailDisplayFormat.preview(snippet: "On November 5, we’re making changes.", subject: subject), "On November 5, we’re making changes.")
        XCTAssertEqual(MailDisplayFormat.preview(snippet: "Hi there", subject: ""), "Hi there")
    }

    func testFolderKindMatchesWholeWordsOnly() {
        XCTAssertEqual(MailboxMatcher.kind(ofName: "Robinhood"), .other)
        XCTAssertEqual(MailboxMatcher.kind(ofName: "Presentations"), .other)
        XCTAssertEqual(MailboxMatcher.kind(ofName: "Rearchived"), .other)
        XCTAssertEqual(MailboxMatcher.kind(ofName: "[Gmail]/Sent Mail"), .sent)
        XCTAssertEqual(MailboxMatcher.kind(ofName: "Sent Items"), .sent)
        XCTAssertEqual(MailboxMatcher.kind(ofName: "[Gmail]/Bin"), .trash)
        XCTAssertEqual(MailboxMatcher.kind(ofName: "Deleted Items"), .trash)
        XCTAssertEqual(MailboxMatcher.kind(ofName: "Junk E-mail"), .spam)
        XCTAssertEqual(MailboxMatcher.kind(ofName: "INBOX.Archive"), .archive)
    }

    func testCanonicalMailboxAliases() {
        XCTAssertEqual(MailboxRequest.parse("spam, junk, trash"), [.canonical(.spam), .canonical(.spam), .canonical(.trash)])
        XCTAssertEqual(MailboxRequest.parse(nil), [.canonical(.everywhere)])
        XCTAssertEqual(MailboxRequest.parseOne("Deleted Items"), .canonical(.trash))
    }

    func testEverywhereResolvesInboxSpamTrashAndAllMail() {
        let folders = [
            FolderHint(name: "INBOX", kind: .inbox),
            FolderHint(name: "[Gmail]/Spam", kind: .spam),
            FolderHint(name: "[Gmail]/Trash", kind: .trash),
            FolderHint(name: "[Gmail]/All Mail", kind: .all)
        ]
        let resolved = MailboxMatcher.resolve([.canonical(.everywhere)], folders: folders)
        let names = Set(resolved.map(\.name))
        XCTAssertEqual(names, ["INBOX", "[Gmail]/Spam", "[Gmail]/Trash", "[Gmail]/All Mail"])
    }

    func testMissingSpamIsReportedEmpty() {
        let resolved = MailboxMatcher.resolve([.canonical(.spam)], folders: [FolderHint(name: "INBOX", kind: .inbox)])
        XCTAssertEqual(resolved.first?.name, "")
        XCTAssertEqual(resolved.first?.requested, "spam")
    }

    func testQueryParsesDatesAndMailbox() {
        let parsed = MailSearchQuery.parse("in:spam after:2026-03-01 before:2026-03-04 Example Store 12345678")
        XCTAssertEqual(parsed.mailbox, "spam")
        XCTAssertEqual(parsed.text, "Example Store 12345678")
        XCTAssertNotNil(parsed.after)
        XCTAssertNotNil(parsed.before)
    }

    func testLocalCursorsRoundTripAndRejectOtherTools() throws {
        let message = LocalPagePosition(date: 1_796_325_441.5, rowID: 42)
        XCTAssertEqual(try LocalCursor.messagePosition(LocalCursor.encode(message)), message)
        let thread = LocalThreadPosition(date: 1_796_325_441, key: "<a:b@x>")
        XCTAssertEqual(try LocalCursor.threadPosition(LocalCursor.encode(thread)), thread)
        XCTAssertEqual(try LocalCursor.olderThan(LocalCursor.encode(olderThan: 20)), 20)
        XCTAssertNil(try LocalCursor.messagePosition(nil))
        XCTAssertThrowsError(try LocalCursor.threadPosition(LocalCursor.encode(message)))
        XCTAssertThrowsError(try LocalCursor.messagePosition("skip:20"))
    }

    private let freshness = MailboxFreshness(syncedAt: nil, syncState: "idle", syncOption: "everything", bodiesSearchable: true)

    private func seedFolders(_ store: MailboxCacheStore, _ account: MailAccount, _ names: [String], complete: Bool = true) {
        store.saveFolders(names.map { MailFolderCount(name: $0, selectable: true) }, accountID: account.id)
        for name in names {
            store.updateFolderSyncState(accountID: account.id, folderName: name, watermark: nil, syncedCount: 1, oldestSyncedAt: nil, isFullySynced: complete)
        }
    }

    func testLocalSearchFindsSpamAndTrashAndFlagsUnsyncedAccounts() throws {
        let (store, dir) = makeTempStore("LocalSearch")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let one = MailAccount(provider: .imap, email: "one@example.com")
        let two = MailAccount(provider: .imap, email: "two@example.com")
        let fresh = MailAccount(provider: .imap, email: "new@example.com")
        seedFolders(store, one, ["INBOX", "Spam", "Trash"])
        seedFolders(store, two, ["INBOX", "Spam", "Trash"])
        var spam = makeSummary("imap|Spam|1", account: one, subject: "Order 12345678", date: "2026-03-02")
        spam.mailbox = "Spam"
        spam.mailboxKind = "spam"
        var trash = makeSummary("imap|Trash|1", account: two, subject: "Order 12345678 copy", date: "2026-03-03")
        trash.mailbox = "Trash"
        trash.mailboxKind = "trash"
        store.saveSummaries([spam, trash, makeSummary("imap|INBOX|5", account: one, subject: "Unrelated", date: "2026-03-02")])

        let result = try LocalMailSearch.search(
            accounts: [(one, freshness), (two, freshness), (fresh, freshness)],
            request: LocalSearchRequest(
                query: "Order 12345678",
                mailbox: "",
                after: MailSearchQuery.parseDate("2026-03-01"),
                before: MailSearchQuery.parseDate("2026-03-04"),
                limit: 20,
                cursor: nil
            ),
            store: store
        )
        XCTAssertEqual(result.status, MailSearchStatus.partial, "a match, but one account has nothing stored")
        XCTAssertEqual(result.messages.map(\.id), ["imap|Trash|1", "imap|Spam|1"])
        XCTAssertEqual(result.total, 2)
        XCTAssertNil(result.nextCursor)
        XCTAssertEqual(result.accounts.first { $0.account == fresh.email }?.status, "not_synced")
        XCTAssertEqual(result.accounts.first { $0.account == one.email }?.complete, true)

        let none = try LocalMailSearch.search(
            accounts: [(one, freshness), (fresh, freshness)],
            request: LocalSearchRequest(query: "nothing-like-this", mailbox: "", limit: nil, cursor: nil),
            store: store
        )
        XCTAssertEqual(none.status, MailSearchStatus.incomplete, "no matches is not trusted while an account isn't stored")
    }

    func testLocalSearchPagesPastOneHundredWithoutRepeatsAndCountsCopiesOnce() throws {
        let (store, dir) = makeTempStore("LocalPaging")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let gmail = MailAccount(provider: .imap, email: "gmail@example.com")
        let other = MailAccount(provider: .imap, email: "other@example.com")
        seedFolders(store, gmail, ["INBOX", "[Gmail]/All Mail"])
        seedFolders(store, other, ["INBOX"])
        func receipt(_ id: String, _ account: MailAccount, _ minute: Int, folder: String = "INBOX", kind: String = "inbox") -> MailSummary {
            MailSummary(
                id: id, accountID: account.id, accountEmail: account.email, from: "Shop <shop@example.com>", to: [account.email],
                subject: "Receipt \(minute)", date: Date(timeIntervalSince1970: 1_800_000_000 + Double(minute) * 60),
                snippet: "", isUnread: false, labels: [], mailbox: folder, mailboxKind: kind
            )
        }
        var rows: [MailSummary] = []
        for minute in 0..<150 {
            let account = minute.isMultiple(of: 2) ? gmail : other
            rows.append(receipt("imap|INBOX|\(minute)", account, minute))
            if account.id == gmail.id {
                rows.append(receipt("imap|[Gmail]/All Mail|\(minute)", account, minute, folder: "[Gmail]/All Mail", kind: "all"))
            }
        }
        store.saveSummaries(rows)

        var seen: [String] = []
        var cursor: LocalPagePosition?
        var pages = 0
        repeat {
            let page = try LocalMailSearch.search(
                accounts: [(gmail, freshness), (other, freshness)],
                request: LocalSearchRequest(query: "receipt", mailbox: "", limit: 40, cursor: cursor),
                store: store
            )
            if pages == 0 {
                XCTAssertEqual(page.total, 150, "the All Mail copy of an Inbox message counts once")
                XCTAssertEqual(page.messages.first?.subject, "Receipt 149")
                // Mail arriving between pages doesn't shift the pages after the cursor.
                store.saveSummaries([receipt("imap|INBOX|new", other, 10_000)])
            }
            seen += page.messages.map(\.id)
            cursor = try LocalCursor.messagePosition(page.nextCursor)
            pages += 1
        } while cursor != nil && pages < 10
        XCTAssertEqual(pages, 4)
        XCTAssertEqual(seen.count, 150)
        XCTAssertEqual(Set(seen).count, 150)
        XCTAssertFalse(seen.contains { $0.contains("All Mail") })

        let capped = try LocalMailSearch.search(
            accounts: [(gmail, freshness), (other, freshness)],
            request: LocalSearchRequest(query: "", mailbox: "", limit: 500, cursor: nil),
            store: store
        )
        XCTAssertEqual(capped.limit, LocalMailSearch.maxLimit)
        XCTAssertEqual(capped.returned, LocalMailSearch.maxLimit)
        XCTAssertTrue(capped.hasMore)
    }

    func testLocalThreadsPageByNewestMessageAndThreadSliceStartsAtTheNewest() throws {
        let (store, dir) = makeTempStore("LocalThreads")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let account = MailAccount(provider: .imap, email: "threads@example.com")
        seedFolders(store, account, ["INBOX"])
        var rows: [MailSummary] = []
        for thread in 0..<30 {
            for reply in 0..<2 {
                rows.append(MailSummary(
                    id: "imap|INBOX|\(thread)-\(reply)", accountID: account.id, accountEmail: account.email,
                    threadID: "<t\(thread)@x>", from: reply == 0 ? "Ann" : "Bob", to: [account.email],
                    subject: "Topic \(thread)", date: Date(timeIntervalSince1970: 1_800_000_000 + Double(thread * 600 + reply * 60)),
                    snippet: "", isUnread: reply == 1, labels: [], mailbox: "INBOX", mailboxKind: "inbox",
                    rfcMessageID: "<t\(thread)\(reply == 0 ? "" : "-r")@x>"
                ))
            }
        }
        store.saveSummaries(rows)

        let first = try LocalMailSearch.threads(account: account, freshness: freshness, query: "", mailbox: nil, limit: 20, cursor: nil, store: store)
        XCTAssertEqual(first.total, 30)
        XCTAssertEqual(first.returned, 20)
        XCTAssertTrue(first.hasMore)
        XCTAssertEqual(first.threads.first?.id, "<t29@x>")
        XCTAssertEqual(first.threads.first?.messageCount, 2)
        XCTAssertEqual(first.threads.first?.participants, ["Ann", "Bob"])
        XCTAssertEqual(first.threads.first?.isUnread, true)
        let second = try LocalMailSearch.threads(
            account: account, freshness: freshness, query: "", mailbox: nil, limit: 20,
            cursor: try LocalCursor.threadPosition(first.nextCursor), store: store
        )
        XCTAssertEqual(second.returned, 10)
        XCTAssertFalse(second.hasMore)
        XCTAssertEqual(Set(first.threads.map(\.id) + second.threads.map(\.id)).count, 30)

        let byReply = LocalMailSearch.threadMembers(account: account, id: "imap|INBOX|7-1", store: store)
        XCTAssertEqual(byReply.key, "<t7@x>")
        XCTAssertEqual(byReply.members.map(\.id), ["imap|INBOX|7-0", "imap|INBOX|7-1"])

        let members = (0..<45).map { index in
            MailSummary(id: "\(index)", accountID: account.id, accountEmail: account.email, from: "A", to: [], subject: "S",
                        date: Date(timeIntervalSince1970: Double(index)), snippet: "", isUnread: false, labels: [])
        }
        let newest = LocalMailSearch.threadSlice(members, skipNewest: 0, limit: 20)
        XCTAssertEqual(newest.slice.map(\.id), (25..<45).map(String.init))
        XCTAssertTrue(newest.hasOlder)
        let oldest = LocalMailSearch.threadSlice(members, skipNewest: 40, limit: 20)
        XCTAssertEqual(oldest.slice.map(\.id), (0..<5).map(String.init))
        XCTAssertFalse(oldest.hasOlder)
    }

    func testListFoldersSkipsCountsByDefault() async throws {
        let mail = MockMailProvider()
        mail.folders = [MailFolderCount(name: "INBOX", messages: 9, unseen: 2, selectable: true)]
        let unnamed = try await mail.listFolders(includeCounts: false)
        XCTAssertNil(unnamed.first?.messages)
        XCTAssertEqual(mail.countFetches, 0)
        let counted = try await mail.listFolders(includeCounts: true)
        XCTAssertEqual(counted.first?.messages, 9)
        XCTAssertEqual(mail.countFetches, 1)
    }

    private func makeSummary(_ id: String, account: MailAccount, subject: String, date: String = "2026-10-12") -> MailSummary {
        MailSummary(
            id: id,
            accountID: account.id,
            accountEmail: account.email,
            from: "Sender <sender@example.com>",
            to: [account.email],
            subject: subject,
            date: MailSearchQuery.parseDate(date),
            snippet: subject,
            isUnread: false,
            labels: [],
            mailbox: "INBOX",
            mailboxKind: "inbox"
        )
    }

    private func makeTempStore(_ name: String) -> (MailboxCacheStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        return (MailboxCacheStore(directoryURL: dir), dir)
    }

    func testHeadersMirrorCooldownWatermarkAndOpenedMailIsKeptComplete() async throws {
        let (store, tempDir) = makeTempStore("MailMCPCacheTests")
        defer { store.close(); try? FileManager.default.removeItem(at: tempDir) }
        let coordinator = MailboxSyncCoordinator()
        let mock = MockMailProvider()
        let account = MailAccount(provider: .imap, email: "cached@example.com", syncScope: .headers, syncSchedule: .hourly)

        mock.folders = [
            MailFolderCount(name: "INBOX", messages: 1, unseen: 1, selectable: true),
            MailFolderCount(name: "Spam", messages: 0, unseen: 0, selectable: true)
        ]
        mock.currentWatermark = "imap:m=1:u=1"
        var invoice = makeSummary("101", account: account, subject: "Invoice 9001", date: "2026-10-01")
        invoice.from = "Example Billing <billing@billing.example.com>"
        mock.store(invoice, mailbox: "INBOX", body: "Full body for Invoice 9001.")

        let policy = CacheSyncPolicy(cooldownSeconds: 60)
        let cached = CachedMailProvider(account: account, base: mock, policy: policy, store: store, coordinator: coordinator)

        await coordinator.syncNow(account: account, provider: mock, policy: policy, store: store)
        XCTAssertEqual(mock.mirrorCalls, 1)
        XCTAssertEqual(mock.rawFetches, 0, "Headers only downloads no message bodies")
        let stats = store.accountStats(accountID: account.id)
        XCTAssertEqual(stats.contentCount, 1)
        XCTAssertEqual(stats.bodyCount, 0)
        XCTAssertGreaterThan(stats.emlBytes, 0)

        // Within the cooldown, search is local.
        let localHits = try await cached.searchFoldered(
            FolderSearchSpec(query: "Invoice 9001", mailboxes: ["INBOX"], after: nil, before: nil, limit: 10)
        )
        XCTAssertEqual(localHits.map(\.subject), ["Invoice 9001"])
        XCTAssertEqual(mock.searchCalls, 0)
        XCTAssertEqual(mock.watermarkCalls, 1, "Only the sync itself read the watermark")

        // Opening fetches the full source once and keeps it.
        let opened = try await cached.getMessage(id: localHits[0].id)
        XCTAssertTrue(opened.body.contains("Full body for Invoice 9001."))
        _ = try await cached.getMessage(id: localHits[0].id)
        XCTAssertEqual(mock.rawFetches, 1)
        XCTAssertEqual(mock.getMessageCalls, 0)
        XCTAssertEqual(store.accountStats(accountID: account.id).fullCount, 1)

        // A later headers pass keeps the opened message complete.
        await coordinator.syncNow(account: account, provider: mock, policy: policy, store: store)
        XCTAssertEqual(store.accountStats(accountID: account.id).fullCount, 1)

        // Cooldown expired, watermark unchanged: one watermark check, still local.
        await coordinator.resetCooldown(accountID: account.id)
        store.saveAccountWatermark(accountID: account.id, watermark: "imap:m=1:u=1", checkedAt: Date().addingTimeInterval(-120), syncedAt: Date().addingTimeInterval(-120))
        let watermarksBefore = mock.watermarkCalls
        let unchanged = try await cached.searchFoldered(
            FolderSearchSpec(query: "Invoice", mailboxes: ["INBOX"], after: nil, before: nil, limit: 10)
        )
        XCTAssertEqual(unchanged.count, 1)
        XCTAssertEqual(mock.watermarkCalls, watermarksBefore + 1)
        XCTAssertEqual(mock.searchCalls, 0)

        // New mail on the server: the server answers, and a mirror pass picks it up.
        await coordinator.resetCooldown(accountID: account.id)
        store.saveAccountWatermark(accountID: account.id, watermark: "imap:m=1:u=1", checkedAt: Date().addingTimeInterval(-120), syncedAt: Date().addingTimeInterval(-120))
        mock.currentWatermark = "imap:m=2:u=2"
        mock.store(makeSummary("102", account: account, subject: "Verification code 448822", date: "2026-10-22"), mailbox: "INBOX", body: "Your verification code is 448822.")
        let fresh = try await cached.searchFoldered(
            FolderSearchSpec(query: "448822", mailboxes: ["INBOX"], after: nil, before: nil, limit: 10)
        )
        XCTAssertEqual(fresh.map(\.subject), ["Verification code 448822"])
        XCTAssertEqual(mock.searchCalls, 1)
        await coordinator.waitForInflight(accountID: account.id)
        XCTAssertEqual(mock.mirrorCalls, 3)

        let followup = try await cached.searchFoldered(
            FolderSearchSpec(query: "448822", mailboxes: ["INBOX"], after: nil, before: nil, limit: 10)
        )
        XCTAssertEqual(followup.count, 1)
        XCTAssertEqual(mock.searchCalls, 1, "Inside the new cooldown, search is local again")
        XCTAssertEqual(store.accountStats(accountID: account.id).contentCount, 2, "The server hit and the mirrored row share one stored message")
    }

    func testMailRemovedFromServerIsKeptRestoredAndSurvivesClearing() async throws {
        let (store, tempDir) = makeTempStore("MailMCPKeepRemovedTests")
        defer { store.close(); try? FileManager.default.removeItem(at: tempDir) }
        let coordinator = MailboxSyncCoordinator()
        let mock = MockMailProvider()
        let account = MailAccount(provider: .imap, email: "keep@example.com", syncScope: .headers)
        mock.folders = [MailFolderCount(name: "INBOX", messages: 3, unseen: 0, selectable: true)]
        mock.store(makeSummary("1", account: account, subject: "Opened receipt", date: "2026-10-03"), mailbox: "INBOX", body: "Receipt body KEEP-1234.")
        mock.store(makeSummary("2", account: account, subject: "Unopened newsletter", date: "2026-10-02"), mailbox: "INBOX", body: "Newsletter body.")
        mock.store(makeSummary("3", account: account, subject: "Deleted while off", date: "2026-10-01"), mailbox: "INBOX", body: "Gone.")
        let keep = CacheSyncPolicy(cooldownSeconds: 60, keepRemovedMail: true)
        let cached = CachedMailProvider(account: account, base: mock, policy: keep, store: store, coordinator: coordinator)
        let removed = MailboxCacheStore.removedFolder
        func keptRows() -> [MailSummary] {
            store.search(accountID: account.id, mailboxes: [removed], query: "", after: nil, before: nil, limit: 10)
        }

        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)
        _ = try await cached.getMessage(id: MessageLocator.imap(folder: "INBOX", uid: "1").wire)

        // Off (the default): mail deleted on the server is deleted here too.
        mock.remove("3", mailbox: "INBOX")
        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)
        XCTAssertEqual(store.accountStats(accountID: account.id).contentCount, 2)
        XCTAssertEqual(store.accountStats(accountID: account.id).removedCount, 0)

        // On: the stored copies move to the local folder, whatever level they hold.
        mock.remove("1", mailbox: "INBOX")
        mock.remove("2", mailbox: "INBOX")
        await coordinator.syncNow(account: account, provider: mock, policy: keep, store: store)
        var stats = store.accountStats(accountID: account.id)
        XCTAssertEqual(stats.removedCount, 2)
        XCTAssertGreaterThan(stats.removedBytes, 0)
        XCTAssertEqual(store.cachedFolders(accountID: account.id).first { $0.name == removed }?.messages, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.removedStore.root.appendingPathComponent(EMLStore.relativePath(accountID: account.id, contentKey: MailboxCacheStore.contentKey(rfcMessageID: "<1@mock.example>", fallback: ""))).path))

        let searchCalls = mock.searchCalls
        let kept = try await cached.searchFoldered(FolderSearchSpec(query: "", mailboxes: [removed], after: nil, before: nil, limit: 10))
        XCTAssertEqual(kept.map(\.subject), ["Opened receipt", "Unopened newsletter"])
        XCTAssertTrue(kept.allSatisfy { MailboxCacheStore.isRemovedID($0.id) })
        let receipt = try await cached.getMessage(id: kept[0].id)
        XCTAssertTrue(receipt.body.contains("KEEP-1234"), "The opened message was kept complete")
        let newsletter = try await cached.getMessage(id: kept[1].id)
        XCTAssertTrue(newsletter.body.hasPrefix("Only the headers"), "Headers only keeps headers")
        XCTAssertEqual(mock.searchCalls, searchCalls, "The local folder never asks the server")

        // Later passes leave kept copies alone instead of trying to fetch or trim them.
        let fetches = mock.rawFetches
        await coordinator.syncNow(account: account, provider: mock, policy: CacheSyncPolicy(scope: .everything, keepRemovedMail: true), store: store)
        XCTAssertEqual(store.accountStats(accountID: account.id).removedCount, 2)
        XCTAssertEqual(mock.rawFetches, fetches)

        // Clearing storage keeps them and lists them again from their files.
        store.clearAll()
        XCTAssertEqual(Set(keptRows().map(\.subject)), ["Opened receipt", "Unopened newsletter"])
        XCTAssertEqual(store.search(accountID: account.id, mailboxes: [removed], query: "KEEP-1234", after: nil, before: nil, limit: 10).count, 1)

        // A message that shows up on the server again goes back to its folder with its stored copy.
        mock.store(makeSummary("1", account: account, subject: "Opened receipt", date: "2026-10-03"), mailbox: "INBOX", body: "Receipt body KEEP-1234.")
        await coordinator.syncNow(account: account, provider: mock, policy: keep, store: store)
        XCTAssertEqual(keptRows().map(\.subject), ["Unopened newsletter"])
        let back = try await cached.getMessage(id: MessageLocator.imap(folder: "INBOX", uid: "1").wire)
        XCTAssertTrue(back.body.contains("KEEP-1234"))
        XCTAssertEqual(mock.rawFetches, fetches, "Restored from the kept copy, not downloaded")
        stats = store.accountStats(accountID: account.id)
        XCTAssertEqual(stats.removedCount, 1)

        // Deleting a kept copy removes it for good, and the folder goes with the last one.
        try await cached.modify(id: keptRows()[0].id, action: .trash, label: nil)
        XCTAssertTrue(keptRows().isEmpty)
        XCTAssertEqual(store.accountStats(accountID: account.id).removedCount, 0)
        XCTAssertNil(store.cachedFolders(accountID: account.id).first { $0.name == removed })

        // Removing the mailbox removes its kept copies.
        mock.remove("1", mailbox: "INBOX")
        await coordinator.syncNow(account: account, provider: mock, policy: keep, store: store)
        XCTAssertEqual(store.accountStats(accountID: account.id).removedCount, 1)
        store.clearAll(accountID: account.id, keepRemoved: false)
        XCTAssertTrue(keptRows().isEmpty)
        XCTAssertTrue(store.removedStore.allFiles(accountID: account.id).isEmpty)
    }

    func testTextMirrorIndexesBodiesAndTracksBandwidth() async throws {
        let (store, tempDir) = makeTempStore("MailMCPTextSyncTests")
        defer { store.close(); try? FileManager.default.removeItem(at: tempDir) }
        let coordinator = MailboxSyncCoordinator()
        let mock = MockMailProvider()
        let account = MailAccount(provider: .imap, email: "text@example.com", syncScope: .noAttachments)
        mock.folders = [MailFolderCount(name: "INBOX", messages: 1, unseen: 0, selectable: true)]
        mock.store(makeSummary("501", account: account, subject: "Receipt #1"), mailbox: "INBOX", body: "Secret body token ALPHA-778899 inside message 501.")
        mock.attachments["501"] = ("scan.pdf", 40_000)

        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)

        let stats = store.accountStats(accountID: account.id)
        XCTAssertEqual(stats.contentCount, 1)
        XCTAssertEqual(stats.bodyCount, 1)
        XCTAssertEqual(stats.fullCount, 0)
        XCTAssertGreaterThan(stats.dailyBandwidthBytes, 0)
        XCTAssertEqual(stats.attachmentCount, 1)
        XCTAssertEqual(stats.storedAttachmentBytes, 0, "Attachments stay on the server")
        XCTAssertLessThan(stats.emlBytes, 20_000)

        let cached = CachedMailProvider(account: account, base: mock, policy: .default, store: store, coordinator: coordinator)
        let hits = try await cached.searchFoldered(
            FolderSearchSpec(query: "ALPHA-778899", mailboxes: ["INBOX"], after: nil, before: nil, limit: 10)
        )
        XCTAssertEqual(hits.map(\.subject), ["Receipt #1"])
        let fetchesBefore = mock.rawFetches
        let message = try await cached.getMessage(id: hits[0].id)
        XCTAssertTrue(message.body.contains("ALPHA-778899"))
        XCTAssertEqual(mock.rawFetches, fetchesBefore, "Text is served from the local .eml")
        XCTAssertEqual(message.attachments.map(\.filename), ["scan.pdf"])
    }

    func testEverythingRanksAttachmentsAndLoweringTheOptionKeepsOpenedMail() async throws {
        let (store, tempDir) = makeTempStore("MailMCPFullSyncTests")
        defer { store.close(); try? FileManager.default.removeItem(at: tempDir) }
        let coordinator = MailboxSyncCoordinator()
        let mock = MockMailProvider()
        var account = MailAccount(provider: .imap, email: "full@example.com", syncScope: .headers)
        mock.folders = [
            MailFolderCount(name: "INBOX", messages: 3, unseen: 0, selectable: true),
            MailFolderCount(name: "Archive", messages: 1, unseen: 0, selectable: true)
        ]
        mock.store(makeSummary("1", account: account, subject: "Opened report"), mailbox: "INBOX", body: "Report")
        mock.attachments["1"] = ("report.pdf", 20_000)
        mock.store(makeSummary("2", account: account, subject: "Big photos"), mailbox: "INBOX", body: "Photos")
        mock.attachments["2"] = ("photos.zip", 300_000)
        mock.store(makeSummary("3", account: account, subject: "Plain note"), mailbox: "INBOX", body: "Note")
        // The same message filed in a second folder (same Message-ID) is stored once.
        mock.store(makeSummary("2", account: account, subject: "Big photos"), mailbox: "Archive", body: "Photos")

        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)
        let cached = CachedMailProvider(account: account, base: mock, policy: .default, store: store, coordinator: coordinator)
        _ = try await cached.getMessage(id: MessageLocator.imap(folder: "INBOX", uid: "1").wire)

        account.syncScope = .everything
        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)
        var stats = store.accountStats(accountID: account.id)
        XCTAssertEqual(stats.envelopeCount, 4)
        XCTAssertEqual(stats.contentCount, 3)
        XCTAssertEqual(stats.fullCount, 3)
        XCTAssertGreaterThan(stats.storedAttachmentBytes, 300_000)

        let ranked = store.largestAttachments(accountID: account.id)
        XCTAssertEqual(ranked.map(\.filename), ["photos.zip", "report.pdf"])
        XCTAssertTrue(ranked.allSatisfy(\.isStored))
        XCTAssertGreaterThan(ranked[0].size, ranked[1].size)
        let fullBytes = store.stats().emlBytes

        account.syncScope = .headers
        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)
        stats = store.accountStats(accountID: account.id)
        XCTAssertEqual(stats.fullCount, 1, "Only the opened message stays complete")
        XCTAssertLessThan(store.stats().emlBytes, fullBytes / 2)
        let after = store.largestAttachments(accountID: account.id)
        XCTAssertEqual(after.map(\.filename), ["photos.zip", "report.pdf"], "Sizes stay listed after trimming")
        XCTAssertEqual(after.map(\.isStored), [false, true])
    }

    func testRemovedAttachmentStaysOffUntilOpened() async throws {
        let (store, tempDir) = makeTempStore("MailMCPOmitAttachmentTests")
        defer { store.close(); try? FileManager.default.removeItem(at: tempDir) }
        let coordinator = MailboxSyncCoordinator()
        let mock = MockMailProvider()
        let account = MailAccount(provider: .imap, email: "omit@example.com", syncScope: .everything)
        mock.folders = [MailFolderCount(name: "INBOX", messages: 1, unseen: 0, selectable: true)]
        mock.store(makeSummary("1", account: account, subject: "Big photos"), mailbox: "INBOX", body: "Photos inside")
        mock.attachments["1"] = ("photos.zip", 300_000)
        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)
        let before = store.stats()
        XCTAssertGreaterThan(before.storedAttachmentBytes, 0)

        let holders = store.contentsWithStoredAttachments(accountID: account.id)
        XCTAssertEqual(holders.count, 1)
        let freed = store.omitAttachments(accountID: account.id, contentKey: holders[0].contentKey, partIDs: holders[0].partIDs)
        XCTAssertGreaterThan(freed, 300_000)
        XCTAssertEqual(store.stats().storedAttachmentBytes, 0)
        XCTAssertEqual(store.largestAttachments(accountID: account.id).map(\.isStored), [false])
        XCTAssertTrue(store.contentsWithStoredAttachments(accountID: account.id).isEmpty)

        let fetches = mock.rawFetches
        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)
        XCTAssertEqual(mock.rawFetches, fetches, "Sync doesn't download a removed attachment again")
        let cached = CachedMailProvider(account: account, base: mock, policy: .default, store: store, coordinator: coordinator)
        let id = MessageLocator.imap(folder: "INBOX", uid: "1").wire
        let message = try await cached.getMessage(id: id)
        XCTAssertTrue(message.body.contains("Photos inside"))
        XCTAssertEqual(message.attachments.map(\.filename), ["photos.zip"])

        let attachmentID = try XCTUnwrap(message.attachments.first?.id)
        let part = try await cached.attachmentBytes(messageID: id, attachmentID: attachmentID)
        XCTAssertEqual(part?.data.count, 300_000)
        XCTAssertEqual(mock.rawFetches, fetches + 1, "Opening it downloads the message again")
        XCTAssertEqual(store.largestAttachments(accountID: account.id).map(\.isStored), [true])
    }

    func testCacheOffSendsEveryRequestToServer() async throws {
        let (store, tempDir) = makeTempStore("MailMCPCacheOffTests")
        defer { store.close(); try? FileManager.default.removeItem(at: tempDir) }
        let coordinator = MailboxSyncCoordinator()
        let mock = MockMailProvider()
        let account = MailAccount(provider: .imap, email: "nocache@example.com")
        mock.folders = [MailFolderCount(name: "INBOX", messages: 1, unseen: 0, selectable: true)]
        mock.store(makeSummary("801", account: account, subject: "Quarterly report"), mailbox: "INBOX", body: "Report body")

        let policy = CacheSyncPolicy(enabled: false)
        let cached = CachedMailProvider(account: account, base: mock, policy: policy, store: store, coordinator: coordinator)
        let spec = FolderSearchSpec(query: "Quarterly", mailboxes: ["INBOX"], after: nil, before: nil, limit: 10)

        let first = try await cached.searchFoldered(spec)
        _ = try await cached.searchFoldered(spec)
        XCTAssertEqual(mock.searchCalls, 2)
        _ = try await cached.getMessage(id: first[0].id)
        _ = try await cached.getMessage(id: first[0].id)
        XCTAssertEqual(mock.getMessageCalls, 2)
        XCTAssertEqual(store.accountStats(accountID: account.id).envelopeCount, 0, "Nothing should be cached")
    }

    func testPagingPastPartiallySyncedWindowIsNotServedFromCache() {
        let (store, tempDir) = makeTempStore("MailMCPPagingEdgeTests")
        defer { store.close(); try? FileManager.default.removeItem(at: tempDir) }
        let account = MailAccount(provider: .imap, email: "window@example.com")
        let oldest = Date().addingTimeInterval(-30 * 86_400)
        store.saveFolders([MailFolderCount(name: "INBOX", messages: 900, unseen: 0, selectable: true)], accountID: account.id)
        store.updateFolderSyncState(accountID: account.id, folderName: "INBOX", watermark: "w", syncedCount: 500, oldestSyncedAt: oldest, isFullySynced: false)

        XCTAssertTrue(store.canSatisfyFromCache(
            accountID: account.id, mailboxes: ["INBOX"], query: "",
            after: nil, before: oldest.addingTimeInterval(10 * 86_400)
        ), "Pages inside the synced window stay local")
        XCTAssertFalse(store.canSatisfyFromCache(
            accountID: account.id, mailboxes: ["INBOX"], query: "",
            after: nil, before: oldest.addingTimeInterval(3_600)
        ), "Pages at the edge of the synced window go to the server")
    }

    func testScheduledSyncSkipsWhenWatermarkUnchanged() async throws {
        let (store, tempDir) = makeTempStore("MailMCPScheduledTests")
        defer { store.close(); try? FileManager.default.removeItem(at: tempDir) }
        let coordinator = MailboxSyncCoordinator()
        let mock = MockMailProvider()
        let account = MailAccount(provider: .imap, email: "sched@example.com", syncSchedule: .every15Minutes)
        mock.folders = [MailFolderCount(name: "INBOX", messages: 1, unseen: 0, selectable: true)]
        mock.currentWatermark = "imap:m=1:u=1"
        mock.store(makeSummary("1001", account: account, subject: "Weekly digest"), mailbox: "INBOX", body: "Digest")

        await coordinator.scheduledSync(account: account, provider: mock, policy: .default, store: store)
        XCTAssertEqual(mock.mirrorCalls, 1, "First scheduled run performs a real pass")

        await coordinator.scheduledSync(account: account, provider: mock, policy: .default, store: store)
        XCTAssertEqual(mock.mirrorCalls, 1, "Unchanged watermark skips the pass")

        mock.currentWatermark = "imap:m=2:u=2"
        await coordinator.scheduledSync(account: account, provider: mock, policy: .default, store: store)
        XCTAssertEqual(mock.mirrorCalls, 2, "Changed watermark triggers a pass")
    }

    func testNewAccountsDefaultToHeadersOnly() {
        let account = MailAccount(provider: .gmail, email: "new@example.com")
        XCTAssertEqual(account.syncScope, .headers)
        XCTAssertNotEqual(account.syncSchedule, .manual)
        XCTAssertEqual(AccountSyncScope.allCases.map(\.title), ["Headers only", "Everything except attachments", "Everything"])
        XCTAssertEqual(AccountSyncScope.allCases.map(\.level), [.headers, .text, .full])
    }

    func testOlderSyncPoliciesMigrateToHeadersOnly() throws {
        func decode(_ fields: [String: Any]) throws -> MailAccount {
            var json: [String: Any] = ["id": UUID().uuidString, "provider": "imap", "email": "legacy@example.com"]
            json.merge(fields) { $1 }
            return try JSONDecoder().decode(MailAccount.self, from: JSONSerialization.data(withJSONObject: json))
        }
        XCTAssertEqual(try decode([:]).syncScope, .headers)
        XCTAssertEqual(try decode(["syncScope": "recent", "syncPolicyVersion": 2]).syncScope, .headers)
        XCTAssertEqual(try decode(["syncScope": "off", "syncPolicyVersion": 2]).syncScope, .headers)
        XCTAssertEqual(try decode(["syncScope": "everything", "syncPolicyVersion": 2]).syncScope, .headers)
        XCTAssertEqual(try decode(["syncSchedule": "manual", "syncPolicyVersion": 2]).syncSchedule, .manual)
        XCTAssertEqual(try decode(["syncSchedule": "manual"]).syncSchedule, MailAccount.defaultSyncSchedule)

        XCTAssertEqual(try decode(["syncScope": "noAttachments", "syncPolicyVersion": 3]).syncScope, .noAttachments)
        XCTAssertEqual(try decode(["syncScope": "everything", "syncPolicyVersion": 3]).syncScope, .headers, "1.6’s Everything without bodies")

        let current = try decode(["syncOption": "everything", "syncScope": "everything", "syncPolicyVersion": 4])
        XCTAssertEqual(current.syncScope, .everything)
        let encoded = try JSONEncoder().encode(current)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["syncOption"] as? String, "everything")
        XCTAssertEqual(json["syncScope"] as? String, "everything", "A value MailMCP 1.6 can still decode")
        XCTAssertEqual(try JSONDecoder().decode(MailAccount.self, from: encoded).syncScope, .everything)

        // MailMCP 1.6 re-saving the vault drops `syncOption`; the mailbox falls back to Headers only.
        XCTAssertEqual(try decode(["syncScope": "everything", "syncPolicyVersion": 4]).syncScope, .headers)
    }

    func testKeepRemovedMailDefaultsOffAndSurvivesSaving() throws {
        XCTAssertFalse(CacheSyncPolicy.default.keepRemovedMail)
        let legacy = try JSONDecoder().decode(CacheSyncPolicy.self, from: Data(#"{"cooldownSeconds": 30}"#.utf8))
        XCTAssertFalse(legacy.keepRemovedMail)
        let on = CacheSyncPolicy(keepRemovedMail: true)
        XCTAssertTrue(try JSONDecoder().decode(CacheSyncPolicy.self, from: JSONEncoder().encode(on)).keepRemovedMail)
    }
}

final class TextQueryTests: XCTestCase {
    func testAlternativesPhrasesAndExclusions() {
        let query = TextQuery.parse(#"invoice OR receipt "order confirmation" -draft"#)
        XCTAssertEqual(query.groups, [["invoice", "receipt"], ["order confirmation"]])
        XCTAssertEqual(query.excluded, ["draft"])
        XCTAssertEqual(query.ftsExpression, #"("invoice" OR "receipt") AND "order confirmation" NOT "draft""#)
    }

    func testBracketGroupsAndPipes() {
        XCTAssertEqual(TextQuery.parse("(flight trip journey) Tokyo").groups, [["flight", "trip", "journey"], ["Tokyo"]])
        XCTAssertEqual(TextQuery.parse("{refund reimbursement}").groups, [["refund", "reimbursement"]])
        XCTAssertEqual(TextQuery.parse("cancel | cancellation").groups, [["cancel", "cancellation"]])
        XCTAssertNil(TextQuery.parse("-spam").ftsExpression)
        XCTAssertTrue(TextQuery.parse("   ").isEmpty)
    }

    func testCacheSearchMatchesAnyAlternative() {
        let (store, dir): (MailboxCacheStore, URL) = {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TextQueryTests-\(UUID().uuidString)", isDirectory: true)
            return (MailboxCacheStore(directoryURL: dir), dir)
        }()
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let account = MailAccount(provider: .imap, email: "q@example.com")
        let subjects = ["Your flight to Tokyo", "Trip itinerary: Osaka", "Hotel booking Tokyo", "Draft trip Tokyo notes"]
        store.saveSummaries(subjects.enumerated().map { index, subject in
            MailSummary(
                id: MessageLocator.imap(folder: "INBOX", uid: "\(index + 1)").wire, accountID: account.id, accountEmail: account.email,
                from: "a@example.com", to: [account.email], subject: subject,
                date: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)), snippet: "", isUnread: false,
                labels: [], mailbox: "INBOX", mailboxKind: "inbox"
            )
        })
        let hits = store.search(accountID: account.id, mailboxes: ["INBOX"], query: "(flight trip) Tokyo -draft", after: nil, before: nil, limit: 10)
        XCTAssertEqual(hits.map(\.subject), ["Your flight to Tokyo"])
        let either = store.search(accountID: account.id, mailboxes: ["INBOX"], query: "Osaka OR hotel", after: nil, before: nil, limit: 10)
        XCTAssertEqual(Set(either.map(\.subject)), ["Trip itinerary: Osaka", "Hotel booking Tokyo"])
    }
}

final class EMLTests: XCTestCase {
    private let raw = Data("""
    From: Ann <ann@example.com>\r
    To: me@example.com\r
    Subject: =?UTF-8?B?Q2Fmw6k=?= plans\r
    Date: Tue, 3 Nov 2026 09:15:00 +0000 (UTC)\r
    Message-ID: <abc@example.com>\r
    References: <root@example.com> <abc-parent@example.com>\r
    MIME-Version: 1.0\r
    Content-Type: multipart/mixed; boundary="b1"\r
    \r
    --b1\r
    Content-Type: text/plain; charset=utf-8\r
    \r
    See you at the café.\r
    --b1\r
    Content-Type: application/pdf; name="menu.pdf"\r
    Content-Disposition: attachment; filename="menu.pdf"\r
    Content-Transfer-Encoding: base64\r
    \r
    \(Data(repeating: 0x41, count: 3_000).base64EncodedString(options: .lineLength76Characters))\r
    --b1--\r

    """.utf8)

    func testEnvelopeAndThreadKey() {
        let envelope = EML.envelope(of: raw)
        XCTAssertEqual(envelope.subject, "Café plans")
        XCTAssertEqual(envelope.messageID, "<abc@example.com>")
        XCTAssertEqual(envelope.threadKey, "<root@example.com>")
        XCTAssertNotNil(envelope.date)
        XCTAssertEqual(EML.storedLevel(raw), .full)
    }

    func testDowngradeKeepsHeadersAndTextAndDropsAttachmentBytes() {
        let text = EML.downgrade(raw, to: .text)
        XCTAssertEqual(EML.storedLevel(text), .text)
        XCTAssertLessThan(text.count, raw.count / 2)
        let parsed = MIMEParser.parse(raw: text)
        XCTAssertTrue(parsed.text.contains("See you at the café."))
        XCTAssertEqual(parsed.attachments.map(\.filename), ["menu.pdf"], "Attachments stay listed as placeholders")
        XCTAssertEqual(EML.envelope(of: text).subject, "Café plans")

        let headers = EML.downgrade(raw, to: .headers)
        XCTAssertEqual(EML.storedLevel(headers), .headers)
        XCTAssertEqual(EML.envelope(of: headers).messageID, "<abc@example.com>")
        XCTAssertEqual(EML.downgrade(text, to: .text), text, "Downgrading to the same level is a no-op")
    }

    func testContentKeyIsSharedByCopiesOfOneMessage() {
        let a = MailboxCacheStore.contentKey(rfcMessageID: "<abc@example.com>", fallback: "imap|INBOX|1")
        let b = MailboxCacheStore.contentKey(rfcMessageID: "<abc@example.com>", fallback: "imap|Archive|7")
        XCTAssertEqual(a, b)
        XCTAssertTrue(a.hasPrefix("m:"))
        XCTAssertEqual(MailboxCacheStore.contentKey(rfcMessageID: nil, fallback: "graph-1"), "id:graph-1")
    }

    func testStoredFilesAreExcludedFromSpotlight() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("EMLStore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = EMLStore(root: dir.appendingPathComponent("mail.noindex", isDirectory: true))
        let account = UUID()
        let written = try store.write(raw, accountID: account, contentKey: "m:abc")
        XCTAssertEqual(store.read(written.path), raw)
        XCTAssertTrue(written.path.hasSuffix(".eml"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mail.noindex/.metadata_never_index").path))
        store.deleteAccount(account)
        XCTAssertNil(store.read(written.path))
    }
}

final class IMAPMirrorParsingTests: XCTestCase {
    func testFetchRecordWithLiteralsFlagsAndSections() throws {
        let header = Data("Message-ID: <x@y>\r\n\r\n".utf8)
        let line = IMAPResponseLine(segments: [
            .text(#"* 3 FETCH (UID 42 FLAGS (\Seen \Flagged) RFC822.SIZE 1234 MODSEQ (77) INTERNALDATE "03-Nov-2026 09:15:00 +0000" BODY[HEADER.FIELDS (MESSAGE-ID)] {\#(header.count)}"#),
            .literal(header),
            .text(")")
        ])
        let record = try XCTUnwrap(IMAPFetchRecord.parse(line))
        XCTAssertEqual(record.sequence, 3)
        XCTAssertEqual(record.uid, 42)
        XCTAssertEqual(record.flags, [#"\Seen"#, #"\Flagged"#])
        XCTAssertEqual(record.size, 1234)
        XCTAssertEqual(record.modSeq, 77)
        XCTAssertEqual(record.sections["HEADER.FIELDS (MESSAGE-ID)"], header)
        XCTAssertNotNil(RFC822.date(from: record.internalDate))
    }

    func testBodyStructureLeavesAndAttachments() throws {
        var parser = IMAPValueParser(text: #"(("TEXT" "PLAIN" ("CHARSET" "utf-8") NIL NIL "7BIT" 120 4 NIL NIL NIL)("TEXT" "HTML" ("CHARSET" "utf-8") NIL NIL "QUOTED-PRINTABLE" 900 20 NIL NIL NIL) "ALTERNATIVE")"#)
        let alternative = try XCTUnwrap(parser.parseAll().first)
        var outer = IMAPValueParser(text: #"("APPLICATION" "PDF" ("NAME" "a.pdf") NIL NIL "BASE64" 4000 NIL ("ATTACHMENT" ("FILENAME" "a.pdf")) NIL)"#)
        let pdf = try XCTUnwrap(outer.parseAll().first)
        let mixed = IMAPValue.list([alternative, pdf, .string(Data("MIXED".utf8))])

        let leaves = IMAPBodyPart.leaves(of: mixed)
        XCTAssertEqual(leaves.map(\.section), ["1.1", "1.2", "2"])
        XCTAssertEqual(leaves.map(\.mimeType).map { $0.lowercased() }, ["text/plain", "text/html", "application/pdf"])
        XCTAssertEqual(leaves.map(\.isAttachment), [false, false, true])
        XCTAssertEqual(leaves[2].filename, "a.pdf")
        XCTAssertEqual(leaves[2].decodedSize, 3000)
    }

    func testModifiedUTF7MailboxNames() {
        XCTAssertEqual(IMAPMailboxName.decode("INBOX"), "INBOX")
        XCTAssertEqual(IMAPMailboxName.decode("&ZeVnLIqe-"), "日本語")
        XCTAssertEqual(IMAPMailboxName.decode("Caf&AOk-"), "Café")
        XCTAssertEqual(IMAPMailboxName.decode("A&-B"), "A&B")
        for name in ["日本語", "Café", "A&B", "[Gmail]/Sent Mail"] {
            XCTAssertEqual(IMAPMailboxName.decode(IMAPMailboxName.encode(name)), name)
        }
    }
}

final class MockMailProvider: MailProviding, @unchecked Sendable {
    var folders: [MailFolderCount] = []
    var messagesByMailbox: [String: [MailSummary]] = [:]
    var bodies: [String: MailMessage] = [:]
    var unreachable = false
    var countFetches = 0
    var preservedUnread: Set<String> = []
    var currentWatermark = "mock:0"
    var watermarkCalls = 0
    var searchCalls = 0
    var getMessageCalls = 0
    var mirrorCalls = 0
    var rawFetches = 0
    /// Attachment name and size, keyed by the id passed to `store` (shared by every folder copy).
    var attachments: [String: (name: String, bytes: Int)] = [:]
    private var originalIDs: [String: String] = [:]

    func fetchWatermark() async throws -> String {
        if unreachable { throw MailMCPError.network("unreachable") }
        watermarkCalls += 1
        return currentWatermark
    }

    /// Deletes the message stored under `id` from `mailbox`, as if it was deleted on the server.
    func remove(_ id: String, mailbox: String) {
        let wire = MessageLocator.imap(folder: mailbox, uid: id).wire
        messagesByMailbox[mailbox]?.removeAll { $0.id == wire }
    }

    /// Lists `summary` in `mailbox`. Copies stored under the same id in several folders share one Message-ID.
    func store(_ summary: MailSummary, mailbox: String, body: String) {
        var row = summary
        row.id = MessageLocator.imap(folder: mailbox, uid: summary.id).wire
        row.mailbox = mailbox
        originalIDs[row.id] = summary.id
        messagesByMailbox[mailbox, default: []].append(row)
        bodies[row.id] = MailMessage(
            id: row.id,
            accountID: row.accountID,
            accountEmail: row.accountEmail,
            threadID: row.threadID,
            from: row.from,
            to: row.to,
            cc: [],
            bcc: [],
            subject: row.subject,
            date: row.date,
            body: body,
            bodyHTML: nil,
            isUnread: row.isUnread,
            labels: row.labels,
            attachments: [],
            mailbox: mailbox,
            mailboxKind: row.mailboxKind
        )
    }

    func testConnection() async throws -> String {
        if unreachable { throw MailMCPError.network("unreachable") }
        return "OK"
    }

    func search(query: String, limit: Int) async throws -> [MailSummary] {
        try await searchFoldered(FolderSearchSpec(query: query, mailboxes: ["INBOX"], after: nil, before: nil, limit: limit))
    }

    func messageCount(query: String) async throws -> Int { 0 }

    func listFolders() async throws -> [MailFolderCount] {
        try await listFolders(includeCounts: false)
    }

    func listFolders(includeCounts: Bool) async throws -> [MailFolderCount] {
        if unreachable { throw MailMCPError.network("unreachable") }
        if includeCounts {
            countFetches += 1
            return folders
        }
        return folders.map { MailFolderCount(name: $0.name, messages: nil, unseen: nil, selectable: $0.selectable, remoteID: $0.remoteID) }
    }

    func resolveMailboxes(_ requested: [String]) async throws -> [ResolvedMailbox] {
        if unreachable { throw MailMCPError.network("unreachable") }
        let hints = folders.map { FolderHint(name: $0.name, remoteID: $0.remoteID) }
        return MailboxMatcher.resolve(requested.flatMap { MailboxRequest.parse($0) }, folders: hints)
    }

    func searchFoldered(_ request: FolderSearchSpec) async throws -> [MailSummary] {
        if unreachable { throw MailMCPError.network("unreachable") }
        searchCalls += 1
        let needle = request.query.lowercased()
        var hits: [MailSummary] = []
        for mailbox in request.mailboxes {
            let rows = messagesByMailbox[mailbox] ?? []
            hits.append(contentsOf: rows.filter { summary in
                let haystack = (summary.subject + " " + summary.snippet + " " + summary.from).lowercased()
                let tokens = needle.split { $0.isWhitespace }.map(String.init).filter { !$0.isEmpty }
                if !tokens.isEmpty, tokens.contains(where: { !haystack.contains($0) }) { return false }
                if let after = request.after, let date = summary.date, date < after { return false }
                if let before = request.before, let date = summary.date, date >= before { return false }
                return true
            })
        }
        return Array(hits.prefix(max(request.limit, 1)))
    }

    func getMessage(id: String) async throws -> MailMessage {
        if unreachable { throw MailMCPError.network("unreachable") }
        getMessageCalls += 1
        guard let message = bodies[id] else {
            throw MailMCPError.provider("not found")
        }
        if message.isUnread {
            preservedUnread.insert(id)
        }
        return message
    }

    func listThreads(query: String?, limit: Int) async throws -> [MailThread] { [] }
    func modify(id: String, action: MailModifyAction, label: String?) async throws {}
    func createDraft(to: [String], cc: [String], bcc: [String], subject: String, body: String) async throws -> String { "draft" }
    func send(to: [String], cc: [String], bcc: [String], subject: String, body: String, extraHeaders: [String: String]) async throws -> String { "sent" }
    func getAttachment(messageID: String, attachmentID: String) async throws -> MailAttachmentData {
        MailAttachmentData(meta: MailAttachmentMeta(id: attachmentID, filename: "a", mimeType: "text/plain", size: 0), dataBase64: "")
    }
    func getThread(id: String, limit: Int) async throws -> [MailMessage] { [] }
    func listDrafts(limit: Int) async throws -> [MailDraft] { [] }
    func updateDraft(id: String, to: [String], cc: [String], bcc: [String], subject: String, body: String) async throws -> String { id }
    func deleteDraft(id: String) async throws {}
    func fileMessage(id: String, folder: String?, addLabels: [String], removeLabels: [String]) async throws {}
    func frequentContacts(limit: Int) async throws -> [MailContact] { [] }

    /// The message as RFC 822 source, with a base64 attachment when one is registered.
    func rawMessage(id: String) -> Data? {
        guard let message = bodies[id] else { return nil }
        let original = originalIDs[id] ?? id
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        var lines = [
            "From: \(message.from)",
            "To: \(message.to.joined(separator: ", "))",
            "Subject: \(message.subject)",
            "Message-ID: <\(original)@mock.example>",
            "MIME-Version: 1.0"
        ]
        if let date = message.date { lines.append("Date: \(formatter.string(from: date))") }
        if let attachment = attachments[original] {
            let payload = Data(repeating: 0x41, count: attachment.bytes).base64EncodedString(options: .lineLength76Characters)
            lines += [
                "Content-Type: multipart/mixed; boundary=\"mock\"", "",
                "--mock", "Content-Type: text/plain; charset=utf-8", "", message.body,
                "--mock", "Content-Type: application/octet-stream; name=\"\(attachment.name)\"",
                "Content-Disposition: attachment; filename=\"\(attachment.name)\"",
                "Content-Transfer-Encoding: base64", "", payload,
                "--mock--", ""
            ]
        } else {
            lines += ["Content-Type: text/plain; charset=utf-8", "", message.body, ""]
        }
        return Data(lines.joined(separator: "\r\n").utf8)
    }
}

extension MockMailProvider: MailMirrorSource {
    /// Lists every folder as fully synced, stores headers, then brings content up to the context's level.
    func mirror(_ context: MirrorContext) async throws -> Bool {
        if unreachable { throw MailMCPError.network("unreachable") }
        mirrorCalls += 1
        let account = context.account
        context.store.saveFolders(folders, accountID: account.id)
        for folder in folders {
            var rows: [MirrorRow] = []
            var headers: [(key: String, header: Data, rawSize: Int?)] = []
            for summary in messagesByMailbox[folder.name] ?? [] {
                guard let raw = rawMessage(id: summary.id) else { continue }
                let header = EML.headerBlock(of: raw)
                let row = MailMirror.row(
                    account: account, id: summary.id, mailbox: folder.name, uid: nil,
                    header: header, flags: summary.labels, isUnread: summary.isUnread
                )
                rows.append(row)
                headers.append((row.contentKey, header, raw.count))
            }
            context.store.saveMirrorRows(rows)
            MailMirror.saveHeaderContent(headers, context: context)
            context.store.updateFolderSyncState(
                accountID: account.id, folderName: folder.name, watermark: currentWatermark,
                syncedCount: rows.count, oldestSyncedAt: rows.compactMap(\.summary.date).min(), isFullySynced: true
            )
        }
        let listed = Set(folders.flatMap { messagesByMailbox[$0.name] ?? [] }.map(\.id))
        let local = context.store.accountRowIDs(accountID: account.id)
        context.store.deleteRows(accountID: account.id, ids: local.keys.filter { !listed.contains($0) })
        guard context.level > .headers else { return true }
        return try await MailMirror.upgradeByRaw(context, source: self)
    }

    func fetchRaw(id: String) async throws -> Data {
        if unreachable { throw MailMCPError.network("unreachable") }
        rawFetches += 1
        guard let raw = rawMessage(id: id) else { throw MailMCPError.provider("not found") }
        return raw
    }
}

final class OAuthLoopbackTests: XCTestCase {
    func testCallbackLineKeepsCodeAndState() throws {
        let url = OAuthLoopbackServer.callbackURL(
            requestLine: "GET /?state=xyz&code=abc HTTP/1.1",
            redirectURI: "http://127.0.0.1:9"
        )
        let items = URLComponents(url: try XCTUnwrap(url), resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first { $0.name == "code" }?.value, "abc")
        XCTAssertEqual(items?.first { $0.name == "state" }?.value, "xyz")
        XCTAssertEqual(url?.host, "127.0.0.1")
        XCTAssertEqual(url?.port, 9)
    }

    func testFaviconIsNotACallback() {
        XCTAssertNil(
            OAuthLoopbackServer.callbackURL(
                requestLine: "GET /favicon.ico HTTP/1.1",
                redirectURI: "http://127.0.0.1:9"
            )
        )
    }

    func testListenerReturnsAuthorizationCode() async throws {
        let server = try await OAuthLoopbackServer.start()
        defer { server.stop() }
        let target = try XCTUnwrap(URL(string: server.redirectURI + "/?code=abc&state=xyz"))
        async let callback = server.nextCallback()
        let (body, response) = try await URLSession.shared.data(from: target)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertTrue(String(data: body, encoding: .utf8)?.contains("signed in") == true)
        let got = try await callback
        let items = URLComponents(url: got, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first { $0.name == "code" }?.value, "abc")
        XCTAssertEqual(items?.first { $0.name == "state" }?.value, "xyz")
    }
}
