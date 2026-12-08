import XCTest
@testable import MailMCP

final class AccountDirectoryTests: XCTestCase {
    func testAutoClassificationSubdomainAggregationAndSentAttribution() {
        let t1 = Date(timeIntervalSince1970: 1_600_000_000)
        let t2 = Date(timeIntervalSince1970: 1_650_000_000)
        let t3 = Date(timeIntervalSince1970: 1_700_000_000)
        let t4 = Date(timeIntervalSince1970: 1_750_000_000)

        let rows: [AccountDirectoryMessageRow] = [
            // Subdomains of same service should collapse to root domain `example-shop.com`
            AccountDirectoryMessageRow(
                contentKey: "k1",
                from: "Example Shop <orders@example-shop.com>",
                to: ["me@example.com"],
                cc: [],
                date: t1,
                mailboxKind: "inbox",
                isUnread: false
            ),
            AccountDirectoryMessageRow(
                contentKey: "k2",
                from: "Example Shop <tracking@mail.example-shop.com>",
                to: ["me@example.com"],
                cc: [],
                date: t3,
                mailboxKind: "inbox",
                isUnread: true
            ),
            // Multi-part TLD service `bank.co.uk`
            AccountDirectoryMessageRow(
                contentKey: "k3",
                from: "Notice <alerts@notify.bank.co.uk>",
                to: ["me@example.com"],
                cc: [],
                date: t2,
                mailboxKind: "inbox",
                isUnread: false
            ),
            // Public domain contacts should stay separated by exact email address
            AccountDirectoryMessageRow(
                contentKey: "k4",
                from: "Alice <alice@gmail.com>",
                to: ["me@example.com"],
                cc: [],
                date: t2,
                mailboxKind: "inbox",
                isUnread: false
            ),
            AccountDirectoryMessageRow(
                contentKey: "k5",
                from: "me@example.com",
                to: ["Alice <alice@gmail.com>", "Bob <bob@gmail.com>"],
                cc: ["me@example.com"],
                date: t4,
                mailboxKind: "sent",
                isUnread: false
            )
        ]

        let snapshot = AccountDirectoryEngine.build(
            accountEmail: "me@example.com",
            rows: rows,
            overrides: AccountDirectoryOverrides()
        )

        XCTAssertEqual(snapshot.summary.totalMessages, 5)
        XCTAssertEqual(snapshot.summary.serviceCount, 2)
        XCTAssertEqual(snapshot.summary.personCount, 2)
        XCTAssertEqual(snapshot.summary.earliestDate, t1)
        XCTAssertEqual(snapshot.summary.latestDate, t4)

        let shop = snapshot.entries.first { $0.id == "domain:example-shop.com" }
        XCTAssertNotNil(shop)
        XCTAssertEqual(shop?.kind, .service)
        XCTAssertEqual(shop?.displayName, "Example Shop")
        XCTAssertEqual(shop?.totalCount, 2)
        XCTAssertEqual(shop?.receivedCount, 2)
        XCTAssertEqual(shop?.sentCount, 0)
        XCTAssertEqual(shop?.unreadCount, 1)
        XCTAssertEqual(shop?.firstSeen, t1)
        XCTAssertEqual(shop?.lastSeen, t3)
        XCTAssertEqual(shop?.addresses.count, 2)

        let bank = snapshot.entries.first { $0.id == "domain:bank.co.uk" }
        XCTAssertNotNil(bank)
        XCTAssertEqual(bank?.domain, "bank.co.uk")
        XCTAssertEqual(bank?.kind, .service)

        let alice = snapshot.entries.first { $0.id == "addr:alice@gmail.com" }
        XCTAssertNotNil(alice)
        XCTAssertEqual(alice?.kind, .person)
        XCTAssertEqual(alice?.totalCount, 2)
        XCTAssertEqual(alice?.receivedCount, 1)
        XCTAssertEqual(alice?.sentCount, 1)
        XCTAssertEqual(alice?.firstSeen, t2)
        XCTAssertEqual(alice?.lastSeen, t4)

        let bob = snapshot.entries.first { $0.id == "addr:bob@gmail.com" }
        XCTAssertNotNil(bob)
        XCTAssertEqual(bob?.kind, .person)
        XCTAssertEqual(bob?.totalCount, 1)
        XCTAssertEqual(bob?.receivedCount, 0)
        XCTAssertEqual(bob?.sentCount, 1)

        // Self address must never appear as a counterparty
        XCTAssertNil(snapshot.entries.first { $0.id.contains("me@example.com") })
    }

    func testManualOverridesSplitGroupKindAndPersistence() {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DirectoryOverrides-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = AccountDirectoryOverrideStore(url: tempURL)
        store.setDomainGrouping(.splitByAddress, for: "acme.example")
        store.setDomainGrouping(.groupByDomain, for: "gmail.com")
        store.setKindOverride(.person, for: "domain:vendor.example")

        // Reload from disk via a fresh store instance
        let reloaded = AccountDirectoryOverrideStore(url: tempURL).load()
        XCTAssertEqual(reloaded.domainGrouping["acme.example"], .splitByAddress)
        XCTAssertEqual(reloaded.domainGrouping["gmail.com"], .groupByDomain)
        XCTAssertEqual(reloaded.kindOverrides["domain:vendor.example"], .person)

        let rows: [AccountDirectoryMessageRow] = [
            AccountDirectoryMessageRow(contentKey: "a1", from: "Jane <jane@acme.example>", to: ["me@example.com"], cc: [], date: Date(), mailboxKind: "inbox", isUnread: false),
            AccountDirectoryMessageRow(contentKey: "a2", from: "John <john@acme.example>", to: ["me@example.com"], cc: [], date: Date(), mailboxKind: "inbox", isUnread: false),
            AccountDirectoryMessageRow(contentKey: "g1", from: "Friend A <a@gmail.com>", to: ["me@example.com"], cc: [], date: Date(), mailboxKind: "inbox", isUnread: false),
            AccountDirectoryMessageRow(contentKey: "g2", from: "Friend B <b@gmail.com>", to: ["me@example.com"], cc: [], date: Date(), mailboxKind: "inbox", isUnread: false),
            AccountDirectoryMessageRow(contentKey: "v1", from: "Support <help@vendor.example>", to: ["me@example.com"], cc: [], date: Date(), mailboxKind: "inbox", isUnread: false)
        ]

        let snapshot = AccountDirectoryEngine.build(accountEmail: "me@example.com", rows: rows, overrides: reloaded)

        // acme.example was split into two individual person entries
        XCTAssertNotNil(snapshot.entries.first { $0.id == "addr:jane@acme.example" && $0.kind == .person && $0.isManuallyOverridden })
        XCTAssertNotNil(snapshot.entries.first { $0.id == "addr:john@acme.example" && $0.kind == .person && $0.isManuallyOverridden })
        // gmail.com was grouped into one service entry
        let gmail = snapshot.entries.first { $0.id == "domain:gmail.com" }
        XCTAssertEqual(gmail?.kind, .service)
        XCTAssertEqual(gmail?.totalCount, 2)
        XCTAssertTrue(gmail?.isManuallyOverridden == true)
        // vendor.example kept domain grouping but kind was overridden to person
        let vendor = snapshot.entries.first { $0.id == "domain:vendor.example" }
        XCTAssertEqual(vendor?.kind, .person)
        XCTAssertTrue(vendor?.isManuallyOverridden == true)

        // Legacy/partial override JSON without schemaVersion or missing keys must decode cleanly
        let partialJSON = Data(#"{"domainGrouping":{"acme.example":"splitByAddress"}}"#.utf8)
        let decodedPartial = try? JSONCoders.decoder.decode(AccountDirectoryOverrides.self, from: partialJSON)
        XCTAssertEqual(decodedPartial?.schemaVersion, 1)
        XCTAssertEqual(decodedPartial?.domainGrouping["acme.example"], .splitByAddress)
        XCTAssertEqual(decodedPartial?.kindOverrides, [:])
    }

    func testCacheStoreDirectoryQuerySpamTrashToggleAndDrilldown() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DirectoryCache-\(UUID().uuidString)", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: dir)
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        let account = MailAccount(provider: .imap, email: "user@example.com", displayName: "Primary", syncScope: .noAttachments)
        let mock = MockMailProvider()
        mock.folders = ["INBOX", "Sent", "Spam", "Trash"].map {
            MailFolderCount(name: $0, messages: 1, unseen: 0, selectable: true)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        mock.store(
            MailSummary(id: "m1", accountID: account.id, accountEmail: account.email, from: "GitHost <notifications@githost.example>", to: [account.email], subject: "PR merged", date: now.addingTimeInterval(-3600), snippet: "Merged", isUnread: true, labels: [], mailbox: "INBOX", mailboxKind: "inbox"),
            mailbox: "INBOX",
            body: "Merged body"
        )
        mock.store(
            MailSummary(id: "m2", accountID: account.id, accountEmail: account.email, from: account.email, to: ["Alex <alex@gmail.com>"], subject: "Hello", date: now.addingTimeInterval(-7200), snippet: "Hi Alex", isUnread: false, labels: [], mailbox: "Sent", mailboxKind: "sent"),
            mailbox: "Sent",
            body: "Hi Alex"
        )
        mock.store(
            MailSummary(id: "m3", accountID: account.id, accountEmail: account.email, from: "Junk <promo@junk.example>", to: [account.email], subject: "Spam offer", date: now.addingTimeInterval(-10800), snippet: "Buy now", isUnread: false, labels: [], mailbox: "Spam", mailboxKind: "spam"),
            mailbox: "Spam",
            body: "Spam"
        )
        mock.store(
            MailSummary(id: "m4", accountID: account.id, accountEmail: account.email, from: "Old <noreply@deleted.example>", to: [account.email], subject: "Trashed mail", date: now.addingTimeInterval(-14400), snippet: "Trash", isUnread: false, labels: [], mailbox: "Trash", mailboxKind: "trash"),
            mailbox: "Trash",
            body: "Trash"
        )

        let coordinator = MailboxSyncCoordinator()
        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)

        let cleanRows = store.directoryMessageRows(accountID: account.id, includeSpamAndTrash: false)
        let cleanSnapshot = AccountDirectoryEngine.build(accountEmail: account.email, rows: cleanRows, includeSpamAndTrash: false)
        XCTAssertEqual(cleanSnapshot.summary.totalMessages, 2)
        XCTAssertNil(cleanSnapshot.entries.first { $0.domain == "junk.example" })
        XCTAssertNil(cleanSnapshot.entries.first { $0.domain == "deleted.example" })

        let allRows = store.directoryMessageRows(accountID: account.id, includeSpamAndTrash: true)
        let allSnapshot = AccountDirectoryEngine.build(accountEmail: account.email, rows: allRows, includeSpamAndTrash: true)
        XCTAssertEqual(allSnapshot.summary.totalMessages, 4)
        XCTAssertNotNil(allSnapshot.entries.first { $0.domain == "junk.example" })
        XCTAssertNotNil(allSnapshot.entries.first { $0.domain == "deleted.example" })

        // Drill-down for GitHost returns only its message
        let gitMessages = store.directoryMessages(
            accountID: account.id,
            accountEmail: account.email,
            addresses: ["notifications@githost.example"],
            includeSpamAndTrash: false
        )
        XCTAssertEqual(gitMessages.map(\.subject), ["PR merged"])

        // Drill-down for Sent counterparty Alex returns the sent email
        let alexMessages = store.directoryMessages(
            accountID: account.id,
            accountEmail: account.email,
            addresses: ["alex@gmail.com"],
            includeSpamAndTrash: false
        )
        XCTAssertEqual(alexMessages.map(\.subject), ["Hello"])
    }
}
