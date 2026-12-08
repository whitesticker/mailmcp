import CryptoKit
import XCTest
@testable import MailMCP

final class VaultStateSyncTests: XCTestCase {
    private struct MockOrderSemanticAnalyzer: OrderSemanticAnalyzer {
        var isAvailable: Bool = true
        var availabilityMessage: String = "Mock Ready"
        let handler: @Sendable (OrderAIPromptInput) -> OrderSemanticOutput

        func analyze(_ input: OrderAIPromptInput) async throws -> OrderSemanticOutput {
            handler(input)
        }
    }

    // MARK: - Obsidian-style Cloud Folder Layout

    func testDefaultVaultSyncFolderLayoutAndSanitization() {
        let customRoot = "/tmp/CustomCloudRoot"
        let folder = Paths.defaultVaultSyncFolder(vaultName: "Work / Personal: 2026", customRootPath: customRoot)
        XCTAssertEqual(folder.deletingLastPathComponent().path, customRoot)
        XCTAssertEqual(folder.lastPathComponent, "Work - Personal- 2026")

        let defaultFolder = Paths.defaultVaultSyncFolder(vaultName: "Personal", customRootPath: nil)
        XCTAssertTrue(defaultFolder.path.hasSuffix("/MailMCP/Personal"))

        let desc = VaultDescriptor(
            id: UUID(),
            name: "Personal",
            localPath: "/tmp/local/MailMCP.vault",
            syncPath: folder.path,
            lastSyncedHash: "",
            lastSyncAt: nil,
            lastSyncStatus: ""
        )
        XCTAssertEqual(desc.replicaURL?.lastPathComponent, "MailMCP.vault")
        XCTAssertEqual(desc.stateDirectoryURL?.lastPathComponent, "state")
        XCTAssertEqual(desc.stateDirectoryURL?.deletingLastPathComponent().path, folder.path)
    }

    // MARK: - Encrypted Per-Device Sync & Conflict-Free Merge

    func testEncryptedMultiDeviceMergeAndCorruptFileSkipping() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("StateSync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vaultID = UUID()
        let accID = UUID()
        let key = SymmetricKey(size: .bits256)
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = t1.addingTimeInterval(120)

        let snapA = DeviceStateSnapshot(
            vaultID: vaultID,
            deviceID: "mac-studio",
            updatedAt: t1,
            orderOverrides: [
                "ord-1": OrderOverrideRecord(orderID: "ord-1", isMarkedDone: true, updatedAt: t1, deviceID: "mac-studio")
            ],
            orderAnalyses: [
                "\(accID.uuidString)|m1": OrderAIAnalysisRecord(
                    key: "\(accID.uuidString)|m1",
                    accountID: accID,
                    messageID: "m1",
                    extractorVersion: 1,
                    isPhysicalOrder: true,
                    merchant: "Summit Outdoor",
                    orderNumber: "SO-1001",
                    itemsSummary: "Ski Poles",
                    totalAmount: "$89.00",
                    status: .shipped,
                    etaText: "Arriving Tue",
                    selectedLinkIndex: 0,
                    updatedAt: t1,
                    deviceID: "mac-studio"
                )
            ],
            tags: [
                "receipts": SyncedTagDefinition(key: "receipts", name: "Receipts", color: "blue", updatedAt: t1, deleted: false, deviceID: "mac-studio")
            ],
            messageTags: [
                "\(accID.uuidString)|ck1|receipts": SyncedMessageTag(accountID: accID.uuidString, contentKey: "ck1", tagKey: "receipts", source: "user", updatedAt: t1, deleted: false, deviceID: "mac-studio")
            ],
            threadTags: [:]
        )

        let snapB = DeviceStateSnapshot(
            vaultID: vaultID,
            deviceID: "macbook-air",
            updatedAt: t2,
            orderOverrides: [
                "ord-1": OrderOverrideRecord(orderID: "ord-1", isMarkedDone: false, updatedAt: t2, deviceID: "macbook-air"),
                "ord-2": OrderOverrideRecord(orderID: "ord-2", isMarkedDone: true, updatedAt: t2, deviceID: "macbook-air")
            ],
            orderAnalyses: [
                "\(accID.uuidString)|m1": OrderAIAnalysisRecord(
                    key: "\(accID.uuidString)|m1",
                    accountID: accID,
                    messageID: "m1",
                    extractorVersion: 2,
                    isPhysicalOrder: true,
                    merchant: "Summit Outdoor Co.",
                    orderNumber: "SO-1001",
                    itemsSummary: "Alpine Touring Ski Poles (120cm)",
                    totalAmount: "$89.00",
                    status: .delivered,
                    etaText: "Delivered",
                    selectedLinkIndex: 0,
                    updatedAt: t1,
                    deviceID: "macbook-air"
                )
            ],
            tags: [
                "gear": SyncedTagDefinition(key: "gear", name: "Gear", color: "green", updatedAt: t2, deleted: false, deviceID: "macbook-air")
            ],
            messageTags: [:],
            threadTags: [:]
        )

        try VaultStateSync.writeSnapshot(snapA, to: dir, key: key)
        try VaultStateSync.writeSnapshot(snapB, to: dir, key: key)

        // Simulate a partial / corrupt iCloud file that must be skipped safely
        try Data("partial-cloud-bytes".utf8).write(to: dir.appendingPathComponent("device-corrupt.enc"))

        let read = VaultStateSync.readAndMergeSnapshots(in: dir, vaultID: vaultID, localDeviceID: "mac-studio", key: key)
        XCTAssertEqual(read.deviceFilesRead, 2)
        XCTAssertEqual(read.skippedFiles, 1)
        let merged = try XCTUnwrap(read.merged)
        XCTAssertEqual(merged.orderOverrides["ord-1"]?.isMarkedDone, false) // t2 wins over t1
        XCTAssertEqual(merged.orderOverrides["ord-2"]?.isMarkedDone, true)
        XCTAssertEqual(merged.orderAnalyses["\(accID.uuidString)|m1"]?.extractorVersion, 2) // higher version wins
        XCTAssertEqual(merged.orderAnalyses["\(accID.uuidString)|m1"]?.itemsSummary, "Alpine Touring Ski Poles (120cm)")
        XCTAssertEqual(Set(merged.tags.keys), ["receipts", "gear"])
        XCTAssertEqual(merged.messageTags.count, 1)
    }

    func testTwoDeviceEndToEndSyncWithIsolatedCacheStores() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TwoMacSync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("iCloud/MailMCP/Personal/state", isDirectory: true)
        let cacheA = MailboxCacheStore(directoryURL: root.appendingPathComponent("macA-cache", isDirectory: true))
        let cacheB = MailboxCacheStore(directoryURL: root.appendingPathComponent("macB-cache", isDirectory: true))
        defer { cacheA.close(); cacheB.close() }

        let vaultID = UUID()
        let key = SymmetricKey(size: .bits256)
        let account = MailAccount(provider: .imap, email: "alex@example.com", displayName: "Demo", syncScope: .noAttachments)
        let mock = MockMailProvider()
        mock.folders = [MailFolderCount(name: "INBOX", messages: 1, unseen: 0, selectable: true)]
        mock.store(
            MailSummary(
                id: "m1",
                accountID: account.id,
                accountEmail: account.email,
                from: "Summit Outdoor <orders@summit.example>",
                to: [account.email],
                subject: "Order #SO-48219 confirmed",
                date: Date(),
                snippet: "Thank you for your order",
                isUnread: false,
                labels: [],
                mailbox: "INBOX",
                mailboxKind: "inbox"
            ),
            mailbox: "INBOX",
            body: "Order #SO-48219 total $120.00"
        )

        let coord = MailboxSyncCoordinator()
        await coord.syncNow(account: account, provider: mock, policy: .default, store: cacheA)
        await coord.syncNow(account: account, provider: mock, policy: .default, store: cacheB)

        // Mac A tags message + marks order done + caches AI analysis
        let wireID = MessageLocator.imap(folder: "INBOX", uid: "m1").wire
        _ = cacheA.applyTags(accountID: account.id, messageIDs: [wireID], threadIDs: [], add: ["Shopping/Ski"], remove: [], source: "user")
        let overridesA = OrderOverrideStore(url: root.appendingPathComponent("macA-overrides.json"))
        overridesA.setMarkedDone("order-48219", isDone: true, deviceID: "mac-a")
        let aiA = OrderAICacheStore(url: root.appendingPathComponent("macA-ai.json"))
        aiA.upsert(OrderAIAnalysisRecord(
            key: OrderAggregator.cacheKey(accountID: account.id, messageID: wireID),
            accountID: account.id,
            messageID: wireID,
            extractorVersion: 1,
            isPhysicalOrder: true,
            merchant: "Summit Outdoor",
            orderNumber: "SO-48219",
            itemsSummary: "Touring Ski Poles",
            totalAmount: "$120.00",
            status: .ordered,
            etaText: nil,
            selectedLinkIndex: nil,
            updatedAt: Date(),
            deviceID: "mac-a"
        ))

        // Sync Mac A -> iCloud folder
        _ = try VaultStateSync.syncVaultState(
            vaultID: vaultID,
            accountIDs: [account.id],
            stateDirectory: stateDir,
            deviceID: "mac-a",
            key: key,
            cacheStore: cacheA,
            overrideStore: overridesA,
            aiCacheStore: aiA
        )

        // Sync Mac B <- iCloud folder (starts completely empty for tags/overrides/AI)
        let overridesB = OrderOverrideStore(url: root.appendingPathComponent("macB-overrides.json"))
        let aiB = OrderAICacheStore(url: root.appendingPathComponent("macB-ai.json"))
        let summaryB = try VaultStateSync.syncVaultState(
            vaultID: vaultID,
            accountIDs: [account.id],
            stateDirectory: stateDir,
            deviceID: "mac-b",
            key: key,
            cacheStore: cacheB,
            overrideStore: overridesB,
            aiCacheStore: aiB
        )

        XCTAssertEqual(summaryB.mergedOverrides, 1)
        XCTAssertEqual(summaryB.mergedAnalyses, 1)
        XCTAssertEqual(summaryB.mergedTags, 1)
        XCTAssertTrue(overridesB.loadMarkedDone().contains("order-48219"))
        XCTAssertEqual(aiB.loadAll().values.first?.itemsSummary, "Touring Ski Poles")
        XCTAssertEqual(cacheB.tagsByMessage(accountID: account.id, ids: [wireID])[wireID], ["Shopping/Ski"])
    }

    // MARK: - CPU / Idle Schedule Policy, 6-Hour Pause & Backfill Progress

    func testIdleCPUThresholdSpikeAbortAndSixHourPause() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var settings = OrderIntelligenceSettings.default
        XCTAssertEqual(settings.startCPUThresholdPercent, 25)
        XCTAssertEqual(settings.abortCPUThresholdPercent, 50)
        XCTAssertEqual(settings.quietDurationSeconds, 60)

        // Idle window tracking: CPU stays <= 25% for 60s -> allowed; spike resets window
        var tracker = SystemIdleWindowTracker()
        tracker.recordSample(cpuPercent: 18, at: t0, lowThreshold: 25)
        XCTAssertEqual(tracker.sustainedLowCPUSeconds(at: t0.addingTimeInterval(30)), 30)
        // Not quiet long enough yet (30s < 60s)
        XCTAssertNotNil(OrderIntelligenceSchedulePolicy.backfillStartDeferReason(
            settings: settings,
            now: t0.addingTimeInterval(30),
            powerDeferReason: nil,
            thermalState: .nominal,
            cpuPercent: 18,
            isDisplayAsleepOrLocked: false,
            sustainedLowCPUSeconds: tracker.sustainedLowCPUSeconds(at: t0.addingTimeInterval(30))
        ))

        // Quiet for 65s while plugged in -> allowed
        tracker.recordSample(cpuPercent: 15, at: t0.addingTimeInterval(65), lowThreshold: 25)
        XCTAssertNil(OrderIntelligenceSchedulePolicy.backfillStartDeferReason(
            settings: settings,
            now: t0.addingTimeInterval(65),
            powerDeferReason: nil,
            thermalState: .nominal,
            cpuPercent: 15,
            isDisplayAsleepOrLocked: false,
            sustainedLowCPUSeconds: tracker.sustainedLowCPUSeconds(at: t0.addingTimeInterval(65))
        ))

        // Screen asleep/locked -> allowed immediately even with 0s quiet window
        XCTAssertNil(OrderIntelligenceSchedulePolicy.backfillStartDeferReason(
            settings: settings,
            now: t0,
            powerDeferReason: nil,
            thermalState: .nominal,
            cpuPercent: 32,
            isDisplayAsleepOrLocked: true,
            sustainedLowCPUSeconds: 0
        ))

        // CPU spike > 50% -> immediate abort!
        XCTAssertNotNil(OrderIntelligenceSchedulePolicy.backfillContinueDeferReason(
            settings: settings,
            now: t0,
            powerDeferReason: nil,
            thermalState: .nominal,
            cpuPercent: 52
        ))
        // CPU at 45% -> continues cleanly
        XCTAssertNil(OrderIntelligenceSchedulePolicy.backfillContinueDeferReason(
            settings: settings,
            now: t0,
            powerDeferReason: nil,
            thermalState: .nominal,
            cpuPercent: 45
        ))

        // Battery or warm thermal state defers start and aborts active pass
        XCTAssertNotNil(OrderIntelligenceSchedulePolicy.backfillStartDeferReason(
            settings: settings,
            now: t0.addingTimeInterval(65),
            powerDeferReason: "running on battery",
            thermalState: .nominal,
            cpuPercent: 10,
            isDisplayAsleepOrLocked: true,
            sustainedLowCPUSeconds: 65
        ))
        XCTAssertNotNil(OrderIntelligenceSchedulePolicy.backfillContinueDeferReason(
            settings: settings,
            now: t0,
            powerDeferReason: nil,
            thermalState: .serious,
            cpuPercent: 10
        ))

        // 6-hour pause blocks start and aborts active run until expiry
        settings.pausedUntil = t0.addingTimeInterval(6 * 3600)
        XCTAssertTrue(settings.isPaused(at: t0.addingTimeInterval(60)))
        XCTAssertNotNil(OrderIntelligenceSchedulePolicy.backfillStartDeferReason(
            settings: settings,
            now: t0.addingTimeInterval(60),
            powerDeferReason: nil,
            thermalState: .nominal,
            cpuPercent: 5,
            isDisplayAsleepOrLocked: true,
            sustainedLowCPUSeconds: 120
        ))
        XCTAssertFalse(settings.isPaused(at: t0.addingTimeInterval(6 * 3600 + 1)))

        // Spike resets sustained low CPU timer
        tracker.recordSample(cpuPercent: 60, at: t0.addingTimeInterval(70), lowThreshold: 25)
        XCTAssertEqual(tracker.sustainedLowCPUSeconds(at: t0.addingTimeInterval(70)), 0)
    }

    func testBackfillStatsCountsAnalyzedAndRemainingWhileSkippingPromos() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BackfillStats-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let aiStore = OrderAICacheStore(url: dir.appendingPathComponent("ai.json"))
        let accID = UUID()
        let now = Date()

        let s1 = MailSummary(id: "m1", accountID: accID, accountEmail: "alice@example.com", from: "Shop <orders@shop.example>", to: [], subject: "Order #1001 confirmed", date: now, snippet: "", isUnread: false, labels: [])
        let s2 = MailSummary(id: "m2", accountID: accID, accountEmail: "alice@example.com", from: "Shop <orders@shop.example>", to: [], subject: "Order #1002 shipped", date: now, snippet: "", isUnread: false, labels: [])
        let promo = MailSummary(id: "m3", accountID: accID, accountEmail: "alice@example.com", from: "Deals <deals@promo.shop.example>", to: [], subject: "50% off Black Friday sale", date: now, snippet: "", isUnread: false, labels: [])
        let hotelConfirm = MailSummary(id: "m4", accountID: accID, accountEmail: "alice@example.com", from: "Hotel <stay@hotel.example>", to: [], subject: "Your reservation confirmation for Friday", date: now, snippet: "Check-in starts at 3 PM", isUnread: false, labels: [])

        aiStore.upsert(OrderAIAnalysisRecord(
            key: OrderAggregator.cacheKey(accountID: accID, messageID: "m1"),
            accountID: accID,
            messageID: "m1",
            extractorVersion: OrderAIAnalysisRecord.currentExtractorVersion,
            isPhysicalOrder: true,
            merchant: "Shop",
            orderNumber: "1001",
            itemsSummary: "Lamp",
            totalAmount: "$35.00",
            status: .ordered,
            etaText: nil,
            selectedLinkIndex: nil,
            updatedAt: now,
            deviceID: "test"
        ))

        let (stats, pending) = OrderIntelligenceRunner.computeBackfillStats(
            summaries: [s1, s2, promo, hotelConfirm],
            aiCacheStore: aiStore
        )
        XCTAssertEqual(stats.totalCandidates, 2)
        XCTAssertEqual(stats.analyzedCount, 1)
        XCTAssertEqual(stats.remainingCount, 1)
        XCTAssertEqual(pending.map(\.id), ["m2"])
    }

    func testHybridRunnerCheckpointsSkipsCachedAndFusesWithRules() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("OrderAI-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let aiStore = OrderAICacheStore(url: dir.appendingPathComponent("ai-cache.json"))

        let accID = UUID()
        let now = Date()
        let realOrderEmail = OrderEmailInput(
            id: "m-real",
            accountID: accID,
            accountEmail: "alex@example.com",
            from: "Northwind <orders@northwind.example>",
            subject: "Your package is on its way",
            date: now,
            body: "Order NW-9921 shipped! Track with UPS: https://www.ups.com/track?tracknum=1Z999AA10123456784. Inside: Thunderbolt 4 Dock (Total $169.00). Estimated arrival Thu."
        )
        let subtleAdEmail = OrderEmailInput(
            id: "m-ad",
            accountID: accID,
            accountEmail: "alex@example.com",
            from: "Sneaky Shop <hello@sneaky.example>",
            subject: "Order confirmed: your VIP access",
            date: now.addingTimeInterval(-60),
            body: "Welcome to our VIP club! No purchase required."
        )

        let analyzer = MockOrderSemanticAnalyzer { input in
            if input.messageID == "m-real" {
                return OrderSemanticOutput(
                    isPhysicalOrder: true,
                    merchant: "Northwind Electronics",
                    orderNumber: "NW-9921",
                    itemsSummary: "Thunderbolt 4 Dock",
                    totalAmount: "$169.00",
                    status: .shipped,
                    etaText: "Arriving Thu",
                    selectedLinkIndex: 0
                )
            } else {
                return OrderSemanticOutput(
                    isPhysicalOrder: false,
                    merchant: nil,
                    orderNumber: nil,
                    itemsSummary: nil,
                    totalAmount: nil,
                    status: nil,
                    etaText: nil,
                    selectedLinkIndex: nil
                )
            }
        }

        // Pass 1: analyzes both
        let pass1 = await OrderIntelligenceRunner.runBatch(
            candidates: [realOrderEmail, subtleAdEmail],
            deviceID: "mac-test",
            maxBatch: 10,
            analyzer: analyzer,
            aiCacheStore: aiStore,
            shouldContinue: { nil }
        )
        XCTAssertEqual(pass1.analyzedCount, 2)
        XCTAssertEqual(pass1.skippedAlreadyCached, 0)

        // Pass 2: skips both because they are already cached
        let pass2 = await OrderIntelligenceRunner.runBatch(
            candidates: [realOrderEmail, subtleAdEmail],
            deviceID: "mac-test",
            maxBatch: 10,
            analyzer: analyzer,
            aiCacheStore: aiStore,
            shouldContinue: { nil }
        )
        XCTAssertEqual(pass2.analyzedCount, 0)
        XCTAssertEqual(pass2.skippedAlreadyCached, 2)

        // Aggregate with AI cache: suppresses subtle ad, enriches real order while preserving deterministic UPS URL!
        let orders = OrderAggregator.aggregate(
            emails: [realOrderEmail, subtleAdEmail],
            markedDoneIDs: [],
            aiCache: aiStore.loadAll()
        )
        XCTAssertEqual(orders.count, 1)
        XCTAssertTrue(orders[0].isAIEnriched)
        XCTAssertEqual(orders[0].merchant, "Northwind Electronics")
        XCTAssertEqual(orders[0].orderNumber, "NW-9921")
        XCTAssertEqual(orders[0].itemsSummary, "Thunderbolt 4 Dock")
        XCTAssertEqual(orders[0].totalAmount, "$169.00")
        XCTAssertEqual(orders[0].shipments.first?.trackingURL, "https://www.ups.com/track?tracknum=1Z999AA10123456784")
    }

    func testGroundingBlocksHallucinatedOrderNumbersAndPromoOverrides() {
        let accID = UUID()
        let promoEmail = OrderEmailInput(
            id: "promo-mattress",
            accountID: accID,
            accountEmail: "alex@example.com",
            from: "Demo Sleep <info@promo.sleep.example>",
            subject: "Ends tomorrow: stacked Black Friday savings",
            date: Date(),
            body: "Save up to $700 on Mattress + Base bundles this weekend only!"
        )
        let promptInput = OrderAIPromptInput.build(from: promoEmail)
        let hallucinated = OrderSemanticOutput(
            isPhysicalOrder: true,
            merchant: "Demo Sleep",
            orderNumber: "12345",
            itemsSummary: "Mattress + Base",
            totalAmount: "$700",
            status: .shipped,
            etaText: "Arriving Tue, Dec 8",
            selectedLinkIndex: nil
        )
        let sanitized = OrderAIGrounding.sanitize(hallucinated, against: promptInput)
        XCTAssertNil(sanitized.orderNumber, "Hallucinated order number absent from email must be stripped")
        XCTAssertNil(sanitized.totalAmount, "Promotional 'save up to $700' must not be treated as order total")
        XCTAssertNil(sanitized.etaText, "Hallucinated ETA with no delivery date cue must be stripped")

        let key = OrderAggregator.cacheKey(accountID: accID, messageID: promoEmail.id)
        let badAI = OrderAIAnalysisRecord(
            key: key,
            accountID: accID,
            messageID: promoEmail.id,
            extractorVersion: OrderAIAnalysisRecord.currentExtractorVersion,
            isPhysicalOrder: true,
            merchant: "Demo Sleep",
            orderNumber: nil,
            itemsSummary: "Mattress + Base",
            totalAmount: nil,
            status: .shipped,
            etaText: nil,
            selectedLinkIndex: nil,
            updatedAt: Date(),
            deviceID: "test"
        )
        let orders = OrderAggregator.aggregate(emails: [promoEmail], markedDoneIDs: [], aiCache: [key: badAI])
        XCTAssertTrue(orders.isEmpty, "AI must never turn a promotional email into a fake order")

        // Friendly iCloud Drive display path check
        let icloudPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/MailMCP/Personal").path
        let desc = VaultDescriptor(
            id: UUID(),
            name: "Personal",
            localPath: "/tmp/local/MailMCP.vault",
            syncPath: icloudPath,
            lastSyncedHash: "",
            lastSyncAt: nil,
            lastSyncStatus: ""
        )
        XCTAssertEqual(desc.displayPath, "iCloud Drive/MailMCP/Personal")
    }

    func testEncryptedTwoDeviceSyncOfFullOrderFeedbackState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FeedbackSync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let cacheA = MailboxCacheStore(directoryURL: root.appendingPathComponent("cacheA", isDirectory: true))
        let cacheB = MailboxCacheStore(directoryURL: root.appendingPathComponent("cacheB", isDirectory: true))
        defer { cacheA.close(); cacheB.close() }

        let vaultID = UUID()
        let accID = UUID()
        let key = SymmetricKey(size: .bits256)

        let fbA = OrderFeedbackStore(url: root.appendingPathComponent("fbA.json"), legacyOverridesURL: nil)
        let ovA = OrderOverrideStore(url: root.appendingPathComponent("ovA.json"))
        let aiA = OrderAICacheStore(url: root.appendingPathComponent("aiA.json"))

        let key1 = OrderAggregator.cacheKey(accountID: accID, messageID: "m1")
        let key2 = OrderAggregator.cacheKey(accountID: accID, messageID: "m2")
        let key3 = OrderAggregator.cacheKey(accountID: accID, messageID: "m3")

        fbA.setManualStatus(orderID: "ord-cancel", anchorEmailKeys: [key1], status: .canceled, deviceID: "mac-a")
        fbA.dismissOrder(
            emailKeys: [key2],
            merchantHint: "Promo Store",
            subjectHint: "Deals",
            alsoIgnoreSenders: ["Promo Store <promo@shop.example>"],
            deviceID: "mac-a"
        )
        fbA.mergeOrders(sourceEmailKey: key1, targetEmailKey: key3, deviceID: "mac-a")
        fbA.promoteEmail(accountID: accID, messageID: "m4", deviceID: "mac-a")

        _ = try VaultStateSync.syncVaultState(
            vaultID: vaultID,
            accountIDs: [accID],
            stateDirectory: stateDir,
            deviceID: "mac-a",
            key: key,
            cacheStore: cacheA,
            overrideStore: ovA,
            feedbackStore: fbA,
            aiCacheStore: aiA
        )

        // Mac B syncs from scratch and receives all feedback types
        let fbB = OrderFeedbackStore(url: root.appendingPathComponent("fbB.json"), legacyOverridesURL: nil)
        let ovB = OrderOverrideStore(url: root.appendingPathComponent("ovB.json"))
        let aiB = OrderAICacheStore(url: root.appendingPathComponent("aiB.json"))

        _ = try VaultStateSync.syncVaultState(
            vaultID: vaultID,
            accountIDs: [accID],
            stateDirectory: stateDir,
            deviceID: "mac-b",
            key: key,
            cacheStore: cacheB,
            overrideStore: ovB,
            feedbackStore: fbB,
            aiCacheStore: aiB
        )

        let syncedB = fbB.load()
        XCTAssertEqual(syncedB.manualStatus(forOrderID: "ord-cancel", emailKeys: [key1]), .canceled)
        XCTAssertTrue(syncedB.activeDismissedEmailKeys.contains(key2))
        XCTAssertTrue(syncedB.activeIgnoredSenderKeys.contains("promo@shop.example"))
        XCTAssertEqual(syncedB.activeManualMerges.count, 1)
        XCTAssertTrue(syncedB.activePromotedEmailKeys.contains(OrderAggregator.cacheKey(accountID: accID, messageID: "m4")))
    }
}
