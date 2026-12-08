import XCTest
@testable import MailMCP

final class OrderTrackingTests: XCTestCase {
    private let accountID = UUID()
    private let accountEmail = "alex@example.com"

    // MARK: - 4-Tier Extractor Tests

    func testTier1SchemaOrgJSONLDAndMicrodata() {
        let jsonLDHTML = """
        <html><head>
        <script type="application/ld+json">
        {
          "@context": "http://schema.org",
          "@type": "ParcelDelivery",
          "carrier": { "@type": "Organization", "name": "UPS" },
          "trackingNumber": "1Z999AA10123456784",
          "trackingUrl": "https://www.ups.com/track?tracknum=1Z999AA10123456784",
          "partOfOrder": { "@type": "Order", "orderNumber": "ORD-7788" }
        }
        </script>
        </head><body><p>Your package shipped.</p></body></html>
        """
        let links1 = OrderTrackingExtractor.extract(bodyText: "Your package shipped.", bodyHTML: jsonLDHTML)
        XCTAssertEqual(links1.count, 1)
        XCTAssertEqual(links1[0].tier, 1)
        XCTAssertEqual(links1[0].source, .schemaOrg)
        XCTAssertEqual(links1[0].carrier, "UPS")
        XCTAssertEqual(links1[0].trackingNumber, "1Z999AA10123456784")
        XCTAssertEqual(links1[0].orderIDHint, "ORD-7788")

        let microdataHTML = """
        <html><body>
        <div itemscope itemtype="http://schema.org/ParcelDelivery">
          <meta itemprop="trackingNumber" content="800011112222" />
          <link itemprop="trackingUrl" href="https://demo-shop.example/apps/redo/track?token=abc123" />
        </div>
        <a href="https://trk.r.us-east-1.awstrack.me/L0/https:%2F%2Fdemo-shop.example%2Fapps%2Fredo%2Ftrack%3Ftoken%3Dabc123">Track your package</a>
        </body></html>
        """
        let links2 = OrderTrackingExtractor.extract(bodyText: "", bodyHTML: microdataHTML)
        XCTAssertEqual(links2.count, 1)
        XCTAssertEqual(links2[0].tier, 1)
        XCTAssertEqual(links2[0].trackingNumber, "800011112222")
        XCTAssertEqual(links2[0].url, "https://demo-shop.example/apps/redo/track?token=abc123")
    }

    func testTier2CarrierURLsUnwrapAndFeedbackFiltering() {
        let html = """
        <html><body>
          <a href="https://www.amazon.com/gp/r.html?U=https%3A%2F%2Fwww.amazon.com%2Fprogress-tracker%2Fpackage%3ForderId%3D112-8493021-4401928">Track package</a>
          <a href="https://www.amazon.com/gp/r.html?U=https%3A%2F%2Fwww.amazon.com%2Fprogress-tracker%2Fpackage%3FitemId%3Dabc">It was great</a>
        </body></html>
        """
        let links = OrderTrackingExtractor.extract(bodyText: "", bodyHTML: html)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links[0].tier, 2)
        XCTAssertEqual(links[0].carrier, "Amazon")
        XCTAssertEqual(links[0].orderIDHint, "112-8493021-4401928")
        XCTAssertEqual(links[0].url, "https://www.amazon.com/progress-tracker/package?orderId=112-8493021-4401928")
    }

    func testQuotedPrintableSoftBreakHealingPreservesHTMLAttrsAndURLParams() {
        // Real-world edge cases:
        // 1) `<a href=\n"https://...">1Z999AA10123456784</a>` must NOT lose `=` in `href=`
        // 2) `https://webtrack.dhlglobalmail.com/orders?trackingNumber=420000009999=\n000011112222` must join WITHOUT turning `=42` into `B`
        let html = """
        <html><body>
          <a href=
        "https://webtrack.dhlglobalmail.com/orders?trackingNumber=420000009999=
        000011112222">TRACK PACKAGE</a>
        </body></html>
        """
        let links = OrderTrackingExtractor.extract(bodyText: "", bodyHTML: html)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links[0].tier, 2)
        XCTAssertEqual(links[0].carrier, "DHL")
        XCTAssertEqual(links[0].trackingNumber, "420000009999000011112222")
    }

    func testTier3MerchantCTAsDedupAndWrapperNoiseExclusion() {
        // Responsive email with 4 duplicate "Track Package" links + unrelated wrapper links (Home, Unsubscribe)
        let html = """
        <html><body>
          <a href="https://click.merchant.example/?qs=home">Merchant Home Page</a>
          <a href="https://click.merchant.example/?qs=trk1">Track Package</a>
          <a href="https://click.merchant.example/?qs=trk2">Track Package</a>
          <a href="https://click.merchant.example/?qs=trk3">Track Package</a>
          <a href="https://click.merchant.example/?qs=unsub">Unsubscribe</a>
          <p>Carrier: FedEx · Tracking number: 394810294812</p>
        </body></html>
        """
        let links = OrderTrackingExtractor.extract(bodyText: "", bodyHTML: html)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links[0].tier, 3)
        XCTAssertEqual(links[0].url, "https://click.merchant.example/?qs=trk1")
        XCTAssertEqual(links[0].trackingNumber, "394810294812")
        XCTAssertEqual(links[0].carrier, "FedEx")
    }

    func testTier3PlainTextAdjacentURLAndDigitalOnlyExclusion() {
        let smsBody = "Harbor Home: Ergonomic Pillow arriving by Fri. Track package:\nhttps://trk.harborhome.example/g/abc123"
        let smsLinks = OrderTrackingExtractor.extract(bodyText: smsBody, bodyHTML: nil)
        XCTAssertEqual(smsLinks.count, 1)
        XCTAssertEqual(smsLinks[0].url, "https://trk.harborhome.example/g/abc123")

        let egiftHTML = """
        <html><body>
          <p>Your order has shipped! Delivery via Email — Electronic Delivery Service: 1046413956. Two $50 eGift Cards.</p>
          <a href="https://orders.example/track">Track My Package</a>
        </body></html>
        """
        let egiftLinks = OrderTrackingExtractor.extract(bodyText: "", bodyHTML: egiftHTML)
        XCTAssertTrue(egiftLinks.isEmpty, "Digital eGift deliveries should not be extracted as physical tracking links")
    }

    func testTier4StandaloneUPSNumberSynthesizesURL() {
        let body = "Your order has shipped! Tracking number: 1Z999AA10123456784"
        let links = OrderTrackingExtractor.extract(bodyText: body, bodyHTML: nil)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links[0].tier, 4)
        XCTAssertEqual(links[0].carrier, "UPS")
        XCTAssertEqual(links[0].trackingNumber, "1Z999AA10123456784")
        XCTAssertEqual(links[0].url, "https://www.ups.com/track?tracknum=1Z999AA10123456784")
    }

    // MARK: - Order Lifecycle Aggregation Tests

    func testGroupsFullOrderLifecycleAndFiltersPromos() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let emails: [OrderEmailInput] = [
            // Promo noise — must be excluded
            OrderEmailInput(
                id: "promo1",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Demo Promo <deals@promo.merchant.example>",
                subject: "DELIVERED: Your NEW Coupon Deals Are Here!",
                date: now.addingTimeInterval(-3600),
                body: "Save 25% off today!"
            ),
            // Food delivery noise — must be excluded
            OrderEmailInput(
                id: "food1",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Uber Receipts <noreply@uber.com>",
                subject: "Your Saturday evening order with Uber Eats",
                date: now.addingTimeInterval(-7200),
                body: "Thanks for ordering dinner."
            ),
            // Real order: Ordered -> Shipped -> Delivered (3 emails, same order #)
            OrderEmailInput(
                id: "ord1",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Summit Outdoor <orders@summit-outdoor.example>",
                subject: "Order #SO-48219 confirmed",
                date: now.addingTimeInterval(-5 * 86_400),
                snippet: "Thank you for your purchase!",
                body: "Order #SO-48219 confirmed. Total: $214.50"
            ),
            OrderEmailInput(
                id: "ord2",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Summit Outdoor <orders@summit-outdoor.example>",
                subject: "A shipment from order #SO-48219 is on the way",
                date: now.addingTimeInterval(-3 * 86_400),
                body: "Track with UPS: https://www.ups.com/WebTracking?trackNums=1Z999AA10123456784"
            ),
            OrderEmailInput(
                id: "ord3",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Summit Outdoor <orders@summit-outdoor.example>",
                subject: "A shipment from order #SO-48219 has been delivered",
                date: now.addingTimeInterval(-1 * 86_400),
                body: "Delivered via UPS 1Z999AA10123456784."
            ),
            // Awaiting shipment order (only Ordered confirmation, no tracking yet)
            OrderEmailInput(
                id: "await1",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Northwind Electronics <orders@northwind.example>",
                subject: "Order Confirmation — #NW-90341",
                date: now.addingTimeInterval(-12 * 3600),
                snippet: "USB-C Thunderbolt Dock",
                body: "Thank you for your order #NW-90341. Order Total: $189.00"
            )
        ]

        let orders = OrderAggregator.aggregate(emails: emails)
        XCTAssertEqual(orders.count, 2)

        let awaiting = orders.first { $0.merchant == "Northwind Electronics" }
        XCTAssertNotNil(awaiting)
        XCTAssertEqual(awaiting?.status, .ordered)
        XCTAssertEqual(awaiting?.shipments.count, 0)
        XCTAssertEqual(awaiting?.totalAmount, "$189.00")

        let summit = orders.first { $0.merchant == "Summit Outdoor" }
        XCTAssertNotNil(summit)
        XCTAssertEqual(summit?.status, .delivered)
        XCTAssertEqual(summit?.emails.count, 3)
        XCTAssertEqual(summit?.shipments.count, 1)
        XCTAssertEqual(summit?.shipments.first?.carrier, "UPS")
        XCTAssertEqual(summit?.shipments.first?.trackingNumber, "1Z999AA10123456784")
        XCTAssertEqual(summit?.totalAmount, "$214.50")
    }

    func testMultiShipmentSplitOrderAndManualOverride() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let emails: [OrderEmailInput] = [
            OrderEmailInput(
                id: "m1",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Acme Marketplace <auto-confirm@marketplace.example>",
                subject: "Ordered 2 items: Towels, Tools",
                date: now.addingTimeInterval(-4 * 86_400),
                body: "Order 112-8493021-4401928 confirmed."
            ),
            OrderEmailInput(
                id: "m2",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Acme Marketplace <order-update@marketplace.example>",
                subject: "Delivered 1 item: Towels",
                date: now.addingTimeInterval(-2 * 86_400),
                body: "Order 112-8493021-4401928 delivered. Tracking: TBA904812340112"
            ),
            OrderEmailInput(
                id: "m3",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Acme Marketplace <shipment-tracking@marketplace.example>",
                subject: "Shipped 1 item: Tools",
                date: now.addingTimeInterval(-1 * 86_400),
                body: "Order 112-8493021-4401928 shipped via USPS https://tools.usps.com/go/TrackConfirmAction?tLabels=9400111899562019384712"
            )
        ]

        let orders = OrderAggregator.aggregate(emails: emails)
        XCTAssertEqual(orders.count, 1)
        XCTAssertEqual(orders[0].shipments.count, 2)
        // One package delivered, second still in transit -> overall order stays active (.shipped)
        XCTAssertEqual(orders[0].status, .shipped)

        // Manual override marks it received
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("order-overrides-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = OrderOverrideStore(url: tmp)
        store.saveMarkedDone([orders[0].id])
        let overridden = OrderAggregator.aggregate(emails: emails, markedDoneIDs: store.loadMarkedDone())
        XCTAssertEqual(overridden[0].status, .delivered)
        XCTAssertTrue(overridden[0].isManuallyMarkedDone)
    }

    func testSpamRescuedOrderAndHideMyEmailMerchant() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let emails = [
            OrderEmailInput(
                id: "sp1",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Bazaar <notify_at_bazaar_example_xyz@icloud.com>",
                subject: "OUT FOR DELIVERY: Portable Mini Camera",
                date: now.addingTimeInterval(-3600),
                body: "Track package: https://webtrack.dhlglobalmail.com/orders?trackingNumber=420000009999000011112222",
                mailbox: "[Gmail]/Spam",
                mailboxKind: "spam"
            )
        ]
        let orders = OrderAggregator.aggregate(emails: emails)
        XCTAssertEqual(orders.count, 1)
        XCTAssertEqual(orders[0].merchant, "Bazaar")
        XCTAssertEqual(orders[0].status, .outForDelivery)
        XCTAssertTrue(orders[0].hasSpamEmail)
        XCTAssertEqual(orders[0].shipments.first?.carrier, "DHL")
    }

    func testRejectsHideMyEmailNewsSpamAndMergesHTMLOrderIDAndFollowUps() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let emails: [OrderEmailInput] = [
            // 1. Hide My Email marketing spam starting with "Shipped ..." -> MUST be rejected
            OrderEmailInput(
                id: "spam-promo",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "MegaStore <email_at_news_megastore_example_xyz@icloud.com>",
                subject: "Shipped Swiftly From local warehouses",
                date: now,
                body: "Receive your items faster from the Local Warehouse!",
                mailbox: "[Gmail]/Spam",
                mailboxKind: "spam"
            ),
            // 2. Amazon Ordered (orderId ONLY inside bodyHTML href) + Shipped + Delivered -> MUST merge into 1 order
            OrderEmailInput(
                id: "amz-ord",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Amazon.com <auto-confirm@amazon.com>",
                subject: "Ordered 2 items: Bath, Adhesives",
                date: now.addingTimeInterval(-3 * 86_400),
                body: "Thanks for your order!",
                bodyHTML: "<a href=\"https://www.amazon.com/gp/your-account/order-details?orderId=114-1234567-7654321\">View order</a>"
            ),
            OrderEmailInput(
                id: "amz-ship",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Amazon <shipment-tracking@amazon.com>",
                subject: "Shipped 2 items: Bath Towels, Hand Tools",
                date: now.addingTimeInterval(-2 * 86_400),
                body: "Track: https://www.amazon.com/progress-tracker/package?orderId=114-1234567-7654321"
            ),
            OrderEmailInput(
                id: "amz-deliv",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Amazon.com <order-update@amazon.com>",
                subject: "Delivered 2 items: Bath Towels, Hand Tools",
                date: now.addingTimeInterval(-1 * 86_400),
                body: "Delivered! https://www.amazon.com/progress-tracker/package?orderId=114-1234567-7654321"
            ),
            // 3. Follow-up delivery notice with NO order number -> MUST merge with merchant's shipping confirmation
            OrderEmailInput(
                id: "opt-ship",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Pacific Optical <info@tr.pacific-optical.example>",
                subject: "Pacific Optical | Shipping Confirmation",
                date: now.addingTimeInterval(-4 * 86_400),
                body: "Order number: 01999111. Tracking number: 1Z999AA10123456784"
            ),
            OrderEmailInput(
                id: "opt-arrived",
                accountID: accountID,
                accountEmail: accountEmail,
                from: "Pacific Optical <info@tr.pacific-optical.example>",
                subject: "Alex, your contacts have arrived",
                date: now.addingTimeInterval(-1 * 86_400),
                body: "Your contacts have arrived at your doorstep!"
            )
        ]

        let orders = OrderAggregator.aggregate(emails: emails)
        XCTAssertEqual(orders.count, 2, "Spam promo rejected, Amazon 3 emails merged into 1, Pacific Optical 2 emails merged into 1")

        let amz = orders.first { $0.orderNumber == "114-1234567-7654321" }
        XCTAssertEqual(amz?.emails.count, 3)
        XCTAssertEqual(amz?.status, .delivered)

        let opt = orders.first { $0.merchant == "Pacific Optical" }
        XCTAssertEqual(opt?.emails.count, 2)
        XCTAssertEqual(opt?.status, .delivered)
    }

    // MARK: - Isolated MailboxCacheStore Integration Test

    func testLocalOrderSearchEndToEndWithIsolatedCacheStore() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("OrdersCache-\(UUID().uuidString)", isDirectory: true)
        let store = MailboxCacheStore(directoryURL: dir)
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let account = MailAccount(provider: .imap, email: "alex@example.com", displayName: "Demo", syncScope: .noAttachments)
        let mock = MockMailProvider()
        mock.folders = ["INBOX", "Spam"].map { MailFolderCount(name: $0, messages: 1, unseen: 0, selectable: true) }

        mock.store(
            MailSummary(
                id: "o1",
                accountID: account.id,
                accountEmail: account.email,
                from: "Cascade Gear <orders@cascade.example>",
                to: [account.email],
                subject: "Order #CG-55120 confirmed",
                date: now.addingTimeInterval(-3 * 86_400),
                snippet: "Thank you for your order #CG-55120",
                isUnread: false,
                labels: [],
                mailbox: "INBOX",
                mailboxKind: "inbox"
            ),
            mailbox: "INBOX",
            body: "Thank you for your order #CG-55120. Order Total: $89.00"
        )
        mock.store(
            MailSummary(
                id: "o2",
                accountID: account.id,
                accountEmail: account.email,
                from: "Cascade Gear <orders@cascade.example>",
                to: [account.email],
                subject: "A shipment from order #CG-55120 is on the way",
                date: now.addingTimeInterval(-1 * 86_400),
                snippet: "Your package has shipped via FedEx",
                isUnread: true,
                labels: [],
                mailbox: "INBOX",
                mailboxKind: "inbox"
            ),
            mailbox: "INBOX",
            body: "Your order #CG-55120 has shipped! Track at https://www.fedex.com/fedextrack/?trknbr=394810294812"
        )
        mock.store(
            MailSummary(
                id: "s1",
                accountID: account.id,
                accountEmail: account.email,
                from: "Bazaar <notify@bazaar.example>",
                to: [account.email],
                subject: "OUT FOR DELIVERY: Vintage Lens",
                date: now.addingTimeInterval(-2 * 86_400),
                snippet: "Out for delivery today",
                isUnread: true,
                labels: [],
                mailbox: "Spam",
                mailboxKind: "spam"
            ),
            mailbox: "Spam",
            body: "Track via UPS: https://www.ups.com/track?tracknum=1Z999AA10123456784"
        )

        let coordinator = MailboxSyncCoordinator()
        await coordinator.syncNow(account: account, provider: mock, policy: .default, store: store)

        let freshness = MailboxFreshness(
            syncedAt: now,
            syncState: "idle",
            syncProgress: nil,
            syncIssue: nil,
            syncOption: "noAttachments",
            bodiesSearchable: true
        )
        let overrideURL = dir.appendingPathComponent("overrides.json")

        // Include Spam = true -> finds both Cascade Gear (2 merged emails) and Bazaar (in Spam)
        let withSpam = try LocalOrderSearch.scan(
            accounts: [(account, freshness)],
            timeRange: .days30,
            includeSpam: true,
            source: LocalOrderMailSource(store: store),
            overrideStore: OrderOverrideStore(url: overrideURL)
        )
        XCTAssertEqual(withSpam.orders.count, 2)
        let cascade = withSpam.orders.first { $0.merchant == "Cascade Gear" }
        XCTAssertEqual(cascade?.emails.count, 2)
        XCTAssertEqual(cascade?.status, .shipped)
        XCTAssertEqual(cascade?.shipments.first?.carrier, "FedEx")
        XCTAssertEqual(cascade?.shipments.first?.trackingNumber, "394810294812")

        // Include Spam = false -> only Cascade Gear
        let noSpam = try LocalOrderSearch.scan(
            accounts: [(account, freshness)],
            timeRange: .days30,
            includeSpam: false,
            source: LocalOrderMailSource(store: store),
            overrideStore: OrderOverrideStore(url: overrideURL)
        )
        XCTAssertEqual(noSpam.orders.count, 1)
        XCTAssertEqual(noSpam.orders[0].merchant, "Cascade Gear")

        // Verify OrderListCacheStore persists and loads per (timeRange, includeSpam) key
        let listCache = OrderListCacheStore(url: dir.appendingPathComponent("order-list-cache.json"))
        listCache.save(orders: withSpam.orders, timeRange: .days30, includeSpam: true)
        listCache.save(orders: noSpam.orders, timeRange: .days30, includeSpam: false)
        XCTAssertEqual(listCache.load(timeRange: .days30, includeSpam: true)?.orders.count, 2)
        XCTAssertEqual(listCache.load(timeRange: .days30, includeSpam: false)?.orders.count, 1)
        XCTAssertNil(listCache.load(timeRange: .days90, includeSpam: true))
    }

    // MARK: - Quality Fixes (CSS Hex Colors, Broken Headers, AI Grounding, Status Priority)

    func testCSSHexColorsAreNeverExtractedAsOrderNumbers() {
        let html = """
        <html><body style="color:#333333;background:#444444;border-color:#999999;">
        <p>Stay tuned: deals and new tools are on the way!</p>
        </body></html>
        """
        let email = OrderEmailInput(
            id: "promo-hex",
            accountID: accountID,
            accountEmail: "alice@example.com",
            from: "Tool Depot <hello@tooldepot.example>",
            subject: "Stay Tuned: Deals, New Tools & More Are Coming",
            date: Date(),
            body: "Stay tuned: deals and new tools are on the way!",
            bodyHTML: html
        )
        let ord = OrderAggregator.extractOrderNumber(subject: email.subject, body: email.body, rawHTML: html, tracking: [])
        XCTAssertNil(ord, "CSS hex colors like #333333 / #444444 must not be extracted as order numbers")
        XCTAssertFalse(OrderAggregator.isValidOrderNumber("333333"))
        XCTAssertFalse(OrderAggregator.isValidOrderNumber("444444"))
        XCTAssertTrue(OrderAggregator.isValidOrderNumber("12345"))

        // Structured HTML orderId= parameter still works
        let htmlWithParam = #"<a href="https://shop.example/track?orderId=114-0000001-0000002">Track</a>"#
        XCTAssertEqual(
            OrderAggregator.extractOrderNumber(subject: "Shipped", body: "Shipped", rawHTML: htmlWithParam, tracking: []),
            "114-0000001-0000002"
        )
    }

    func testMerchantNameCleansMalformedQuotesAndDomainSuffixes() {
        let broken = OrderAggregator.extractMerchantName(
            from: #"Com" <return@exampleshop.com>"#,
            subject: "Your refund confirmation",
            body: ""
        )
        XCTAssertEqual(broken, "Exampleshop")
        XCTAssertEqual(OrderAggregator.cleanMerchantDisplay("Acme.com"), "Acme")
        XCTAssertEqual(OrderAggregator.cleanMerchantDisplay("Acme"), "Acme")
        XCTAssertEqual(OrderAggregator.normalizeMerchantKey("Acme.com"), OrderAggregator.normalizeMerchantKey("Acme"))
    }

    func testHighConfidenceRuleStageNotOverturnedByAIAndNoisyETASanitized() {
        let now = Date()
        let orderedEmail = OrderEmailInput(
            id: "m-ord",
            accountID: accountID,
            accountEmail: "alice@example.com",
            from: "ShopMart.com <auto@shopmart.example>",
            subject: "Ordered 1 item: Camping Lantern",
            date: now.addingTimeInterval(-3600),
            body: "Order #SM-778899 total $24.50"
        )
        let returnAccepted = OrderEmailInput(
            id: "m-ret",
            accountID: accountID,
            accountEmail: "alice@example.com",
            from: "Outdoor Hub <returns@outdoorhub.example>",
            subject: "Your return request has been accepted",
            date: now,
            body: "Return accepted for order #OH-55221"
        )
        let deliveryAttempted = OrderEmailInput(
            id: "m-att",
            accountID: accountID,
            accountEmail: "alice@example.com",
            from: "ShopMart <shipping@shopmart.example>",
            subject: "Delivery attempted: Hiking Boots",
            date: now,
            body: "Order #SM-991122 carrier attempted delivery"
        )

        let keyOrd = OrderAggregator.cacheKey(accountID: accountID, messageID: orderedEmail.id)
        let keyRet = OrderAggregator.cacheKey(accountID: accountID, messageID: returnAccepted.id)
        let aiCache: [String: OrderAIAnalysisRecord] = [
            keyOrd: OrderAIAnalysisRecord(
                key: keyOrd,
                accountID: accountID,
                messageID: orderedEmail.id,
                extractorVersion: OrderAIAnalysisRecord.currentExtractorVersion,
                isPhysicalOrder: true,
                merchant: "ShopMart.com",
                orderNumber: "SM-778899",
                itemsSummary: "Shopped as ordered",
                totalAmount: "$24.50",
                status: .delivered, // Hallucinated status for an "Ordered 1 item" email
                etaText: "N/A",
                selectedLinkIndex: nil,
                updatedAt: now,
                deviceID: "test"
            ),
            keyRet: OrderAIAnalysisRecord(
                key: keyRet,
                accountID: accountID,
                messageID: returnAccepted.id,
                extractorVersion: OrderAIAnalysisRecord.currentExtractorVersion,
                isPhysicalOrder: true,
                merchant: "Outdoor Hub",
                orderNumber: "OH-55221",
                itemsSummary: "Touring Boots",
                totalAmount: nil,
                status: .delivered, // Hallucinated status for return request accepted
                etaText: "Awaiting ETA",
                selectedLinkIndex: nil,
                updatedAt: now,
                deviceID: "test"
            )
        ]

        let orders = OrderAggregator.aggregate(
            emails: [orderedEmail, returnAccepted, deliveryAttempted],
            aiCache: aiCache
        )
        XCTAssertEqual(orders.count, 3)

        let ordRecord = orders.first { $0.orderNumber == "SM-778899" }
        XCTAssertEqual(ordRecord?.status, .ordered, "High-confidence Ordered subject must not be flipped to Delivered by AI")
        XCTAssertEqual(ordRecord?.merchant, "ShopMart", "AI merchant .com suffix must be cleaned consistently")
        XCTAssertEqual(ordRecord?.itemsSummary, "Camping Lantern", "Boilerplate 'Shopped as ordered' must be rejected in favor of rule item summary")

        let retRecord = orders.first { $0.orderNumber == "OH-55221" }
        XCTAssertEqual(retRecord?.status, .returned)

        let attRecord = orders.first { $0.orderNumber == "SM-991122" }
        XCTAssertEqual(attRecord?.status, .delayed)

        // Verify ETA sanitizer catches placeholders and policy text
        XCTAssertNil(OrderAIGrounding.sanitizeETA("N/A"))
        XCTAssertNil(OrderAIGrounding.sanitizeETA("Awaiting ETA"))
        XCTAssertNil(OrderAIGrounding.sanitizeETA("Orders typically ship within 3-5 business days, often sooner."))
        XCTAssertEqual(OrderAIGrounding.sanitizeETA("Wed, Dec 2"), "Wed, Dec 2")
    }

    // MARK: - Deterministic Feedback Overrides (Delivered, Canceled, Not an Order, Merge/Unmerge, Mark as Order)

    func testFeedbackStatusOverridesDismissalSenderIgnoreCrossAccountMergeAndPromotion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("OrderFeedback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fbStore = OrderFeedbackStore(
            url: dir.appendingPathComponent("order-feedback.json"),
            legacyOverridesURL: nil
        )

        let accA = UUID()
        let accB = UUID()
        let now = Date()

        let primaryOrder = OrderEmailInput(
            id: "m-shop",
            accountID: accA,
            accountEmail: "alice@example.com",
            from: "Alpine Sports <orders@alpinesports.example>",
            subject: "Confirmation of Your Order",
            date: now.addingTimeInterval(-7200),
            body: "Order #00012345 total $210.00"
        )
        let crossAccountReply = OrderEmailInput(
            id: "m-support",
            accountID: accB,
            accountEmail: "alt@example.com",
            from: "Info <info@alpinesports.example>",
            subject: "Re: Order #00012345 — Helmet cancellation",
            date: now.addingTimeInterval(-3600),
            body: "Your order has been canceled per request. Order #00012345."
        )
        let foodAlias1 = OrderEmailInput(
            id: "m-food-1",
            accountID: accA,
            accountEmail: "alice@example.com",
            from: "Sandwich Co <sandwich_alias_1@icloud.com>",
            subject: "Sandwich Co Order Received",
            date: now.addingTimeInterval(-1800),
            body: "Order #88441122 total $14.20"
        )
        let otherHMEAlias = OrderEmailInput(
            id: "m-hme-2",
            accountID: accA,
            accountEmail: "alice@example.com",
            from: "Camera Shop <camera_alias_2@icloud.com>",
            subject: "Order Confirmation #CAM-9090",
            date: now.addingTimeInterval(-900),
            body: "Order #CAM-9090 total $499.00"
        )
        let missedNonMatchingEmail = OrderEmailInput(
            id: "m-missed",
            accountID: accA,
            accountEmail: "alice@example.com",
            from: "Boutique Studio <hello@studio.example>",
            subject: "Your custom ceramic mug is being crafted!",
            date: now,
            body: "Thanks for supporting our studio, we will let you know when it leaves."
        )

        let allEmails = [primaryOrder, crossAccountReply, foodAlias1, otherHMEAlias, missedNonMatchingEmail]

        // Baseline: cross-account order is split, missed email is excluded, food & camera are included
        let baseline = OrderAggregator.aggregate(emails: allEmails, feedback: fbStore.load())
        XCTAssertEqual(baseline.count, 4)
        XCTAssertFalse(baseline.contains { $0.emails.contains { $0.messageID == "m-missed" } })

        // 1. Cross-account manual merge: merge support reply (accB) into Alpine Sports (accA)
        let srcKey = OrderAggregator.cacheKey(accountID: accB, messageID: "m-support")
        let dstKey = OrderAggregator.cacheKey(accountID: accA, messageID: "m-shop")
        fbStore.mergeOrders(sourceEmailKey: srcKey, targetEmailKey: dstKey, deviceID: "mac-1")

        // 2. Ignore Hide My Email alias for Sandwich Co — must NOT block Camera Shop's @icloud.com alias!
        let foodKey = OrderAggregator.cacheKey(accountID: accA, messageID: "m-food-1")
        fbStore.dismissOrder(
            emailKeys: [foodKey],
            merchantHint: "Sandwich Co",
            subjectHint: "Sandwich Co Order Received",
            alsoIgnoreSenders: [foodAlias1.from],
            deviceID: "mac-1"
        )

        // 3. Promote missed email as an order
        fbStore.promoteEmail(accountID: accA, messageID: "m-missed", deviceID: "mac-1")

        // 4. Mark Camera Shop order as Canceled via anchor email key
        let camKey = OrderAggregator.cacheKey(accountID: accA, messageID: "m-hme-2")
        fbStore.setManualStatus(
            orderID: "synthetic-old-id",
            anchorEmailKeys: [camKey],
            status: .canceled,
            deviceID: "mac-1"
        )

        let afterFeedback = OrderAggregator.aggregate(emails: allEmails, feedback: fbStore.load())
        XCTAssertEqual(afterFeedback.count, 3, "Expected Alpine Sports (merged), Camera Shop (canceled), and Boutique Studio (promoted)")

        let alpine = try XCTUnwrap(afterFeedback.first { $0.merchant == "Alpine Sports" })
        XCTAssertEqual(alpine.emails.count, 2, "Cross-account emails should merge cleanly")
        XCTAssertTrue(alpine.isManuallyMerged)
        XCTAssertEqual(alpine.status, .canceled)

        let cam = try XCTUnwrap(afterFeedback.first { $0.merchant == "Camera Shop" })
        XCTAssertEqual(cam.status, .canceled, "Manual canceled status should match via anchorEmailKeys even if orderID changed")
        XCTAssertEqual(cam.manualStatus, .canceled)

        let studio = try XCTUnwrap(afterFeedback.first { $0.merchant == "Boutique Studio" })
        XCTAssertTrue(studio.isManuallyPromoted)
        XCTAssertEqual(studio.status, .ordered)

        // 5. Unmerge Alpine Sports -> splits back into 2 orders, and Reset Status on Camera Shop -> returns to .ordered
        fbStore.unmergeOrder(emailKeys: alpine.emailKeys, deviceID: "mac-1")
        fbStore.setManualStatus(orderID: cam.id, anchorEmailKeys: cam.emailKeys, status: nil, deviceID: "mac-1")
        let afterUndo = OrderAggregator.aggregate(emails: allEmails, feedback: fbStore.load())
        XCTAssertEqual(afterUndo.count, 4)
        XCTAssertEqual(afterUndo.first { $0.merchant == "Camera Shop" }?.status, .ordered)
    }

    func testPromotedEmailFetchedEvenWhenNotMatchedByFTS() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("OrderPromo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MailboxCacheStore(directoryURL: dir)
        defer { store.close() }
        let account = MailAccount(provider: .imap, email: "alice@example.com", displayName: "Demo", syncScope: .noAttachments)
        let mock = MockMailProvider()
        mock.folders = [MailFolderCount(name: "INBOX", messages: 1, unseen: 0, selectable: true)]
        let now = Date()
        mock.store(
            MailSummary(
                id: "501",
                accountID: account.id,
                accountEmail: account.email,
                from: "Artisan Pottery <hello@pottery.example>",
                to: [account.email],
                subject: "Kiln batch #4 is finished",
                date: now.addingTimeInterval(-60 * 86_400), // older than 30d window
                snippet: "Your mug is ready",
                isUnread: false,
                labels: [],
                mailbox: "INBOX",
                mailboxKind: "inbox"
            ),
            mailbox: "INBOX",
            body: "Your handmade mug is ready and heading out soon."
        )

        await MailboxSyncCoordinator().syncNow(account: account, provider: mock, policy: .default, store: store)

        let freshness = MailboxFreshness(syncedAt: now, syncState: "idle", syncProgress: nil, syncIssue: nil, syncOption: "noAttachments", bodiesSearchable: true)
        let fbStore = OrderFeedbackStore(url: dir.appendingPathComponent("feedback.json"), legacyOverridesURL: nil)

        // Not matched by FTS and outside 30d window
        let before = try LocalOrderSearch.scan(
            accounts: [(account, freshness)],
            timeRange: .days30,
            includeSpam: true,
            source: LocalOrderMailSource(store: store),
            feedbackStore: fbStore
        )
        XCTAssertTrue(before.orders.isEmpty)

        // User clicks "Mark as Order"
        let wireID = MessageLocator.imap(folder: "INBOX", uid: "501").wire
        fbStore.promoteEmail(accountID: account.id, messageID: wireID, deviceID: "mac-1")

        let after = try LocalOrderSearch.scan(
            accounts: [(account, freshness)],
            timeRange: .days30,
            includeSpam: true,
            source: LocalOrderMailSource(store: store),
            feedbackStore: fbStore
        )
        XCTAssertEqual(after.orders.count, 1)
        XCTAssertEqual(after.orders[0].merchant, "Artisan Pottery")
        XCTAssertTrue(after.orders[0].isManuallyPromoted)
    }
}
