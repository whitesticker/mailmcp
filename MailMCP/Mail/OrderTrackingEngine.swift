import Foundation

// MARK: - Core Order & Tracking Data Models (UI-free, SQLite-free)

enum OrderLifecycleStatus: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case ordered = "Ordered"
    case shipped = "Shipped"
    case outForDelivery = "Out for Delivery"
    case delayed = "Delayed"
    case readyForPickup = "Ready for Pickup"
    case delivered = "Delivered"
    case returned = "Returned"
    case canceled = "Canceled"

    var id: String { rawValue }

    var isActive: Bool {
        switch self {
        case .ordered, .shipped, .outForDelivery, .delayed, .readyForPickup:
            return true
        case .delivered, .returned, .canceled:
            return false
        }
    }

    /// 0 = Ordered, 1 = Shipped/Delayed, 2 = Out for Delivery / Pickup, 3 = Delivered/Returned, -1 = Canceled.
    var progressStep: Int {
        switch self {
        case .ordered: return 0
        case .shipped, .delayed: return 1
        case .outForDelivery, .readyForPickup: return 2
        case .delivered, .returned: return 3
        case .canceled: return -1
        }
    }

    /// Progression rank used when combining multiple emails for one order.
    var progressionRank: Int {
        switch self {
        case .ordered: return 1
        case .shipped: return 2
        case .delayed: return 3
        case .outForDelivery: return 4
        case .readyForPickup: return 4
        case .delivered: return 5
        case .returned: return 6
        case .canceled: return 6
        }
    }
}

enum TrackingExtractionSource: String, Codable, Hashable, Sendable {
    case schemaOrg = "Schema.org"
    case carrierURL = "Direct Carrier URL"
    case trackingCTA = "Merchant Track Link"
    case trackingNumber = "Tracking # Detected"
}

struct ExtractedTrackingLink: Codable, Hashable, Sendable, Identifiable {
    var carrier: String?
    var trackingNumber: String?
    var url: String?
    var label: String?
    var source: TrackingExtractionSource
    var tier: Int
    var orderIDHint: String?

    var id: String {
        "\(tier)|\(carrier ?? "")|\(trackingNumber ?? "")|\(url ?? "")"
    }
}

struct OrderEmailInput: Sendable, Hashable {
    var id: String
    var accountID: UUID
    var accountEmail: String
    var threadID: String?
    var from: String
    var subject: String
    var date: Date?
    var snippet: String
    var body: String
    var bodyHTML: String?
    var mailbox: String?
    var mailboxKind: String?

    init(
        id: String,
        accountID: UUID,
        accountEmail: String,
        threadID: String? = nil,
        from: String,
        subject: String,
        date: Date? = nil,
        snippet: String = "",
        body: String = "",
        bodyHTML: String? = nil,
        mailbox: String? = nil,
        mailboxKind: String? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.accountEmail = accountEmail
        self.threadID = threadID
        self.from = from
        self.subject = subject
        self.date = date
        self.snippet = snippet
        self.body = body
        self.bodyHTML = bodyHTML
        self.mailbox = mailbox
        self.mailboxKind = mailboxKind
    }

    init(message: MailMessage, snippet: String = "") {
        self.init(
            id: message.id,
            accountID: message.accountID,
            accountEmail: message.accountEmail,
            threadID: message.threadID,
            from: message.from,
            subject: message.subject,
            date: message.date,
            snippet: snippet,
            body: message.body,
            bodyHTML: message.bodyHTML,
            mailbox: message.mailbox,
            mailboxKind: message.mailboxKind
        )
    }

    var isFromSpam: Bool {
        if mailboxKind?.lowercased() == "spam" { return true }
        if let mb = mailbox?.lowercased(), mb.contains("spam") || mb.contains("junk") { return true }
        return false
    }
}

struct OrderShipment: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var label: String
    var carrier: String
    var trackingNumber: String?
    var trackingURL: String?
    var status: OrderLifecycleStatus
    var etaText: String?
    var source: TrackingExtractionSource
    var lastUpdatedAt: Date
}

struct OrderEmailEvent: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var accountID: UUID
    var accountEmail: String
    var messageID: String
    var folder: String
    var isFromSpam: Bool
    var stage: String
    var stageStatus: OrderLifecycleStatus
    var subject: String
    var from: String
    var date: Date
    var snippet: String
    var tracking: [ExtractedTrackingLink]
}

struct OrderRecord: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var merchant: String
    var orderNumber: String?
    var itemsSummary: String
    var totalAmount: String?
    var accountID: UUID
    var accountEmail: String
    var orderedAt: Date
    var lastUpdatedAt: Date
    var status: OrderLifecycleStatus
    var isManuallyMarkedDone: Bool = false
    var manualStatus: OrderLifecycleStatus? = nil
    var isManuallyMerged: Bool = false
    var isManuallyPromoted: Bool = false
    var isAIEnriched: Bool = false
    var shipments: [OrderShipment]
    var emails: [OrderEmailEvent]

    enum CodingKeys: String, CodingKey {
        case id, merchant, orderNumber, itemsSummary, totalAmount
        case accountID, accountEmail, orderedAt, lastUpdatedAt, status
        case isManuallyMarkedDone, manualStatus, isManuallyMerged, isManuallyPromoted, isAIEnriched
        case shipments, emails
    }

    init(
        id: String,
        merchant: String,
        orderNumber: String?,
        itemsSummary: String,
        totalAmount: String?,
        accountID: UUID,
        accountEmail: String,
        orderedAt: Date,
        lastUpdatedAt: Date,
        status: OrderLifecycleStatus,
        isManuallyMarkedDone: Bool = false,
        manualStatus: OrderLifecycleStatus? = nil,
        isManuallyMerged: Bool = false,
        isManuallyPromoted: Bool = false,
        isAIEnriched: Bool = false,
        shipments: [OrderShipment],
        emails: [OrderEmailEvent]
    ) {
        self.id = id
        self.merchant = merchant
        self.orderNumber = orderNumber
        self.itemsSummary = itemsSummary
        self.totalAmount = totalAmount
        self.accountID = accountID
        self.accountEmail = accountEmail
        self.orderedAt = orderedAt
        self.lastUpdatedAt = lastUpdatedAt
        self.status = status
        self.isManuallyMarkedDone = isManuallyMarkedDone
        self.manualStatus = manualStatus ?? (isManuallyMarkedDone ? .delivered : nil)
        self.isManuallyMerged = isManuallyMerged
        self.isManuallyPromoted = isManuallyPromoted
        self.isAIEnriched = isAIEnriched
        self.shipments = shipments
        self.emails = emails
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        merchant = try c.decode(String.self, forKey: .merchant)
        orderNumber = try c.decodeIfPresent(String.self, forKey: .orderNumber)
        itemsSummary = try c.decode(String.self, forKey: .itemsSummary)
        totalAmount = try c.decodeIfPresent(String.self, forKey: .totalAmount)
        accountID = try c.decode(UUID.self, forKey: .accountID)
        accountEmail = try c.decode(String.self, forKey: .accountEmail)
        orderedAt = try c.decode(Date.self, forKey: .orderedAt)
        lastUpdatedAt = try c.decode(Date.self, forKey: .lastUpdatedAt)
        status = try c.decode(OrderLifecycleStatus.self, forKey: .status)
        isManuallyMarkedDone = try c.decodeIfPresent(Bool.self, forKey: .isManuallyMarkedDone) ?? false
        manualStatus = try c.decodeIfPresent(OrderLifecycleStatus.self, forKey: .manualStatus) ?? (isManuallyMarkedDone ? .delivered : nil)
        isManuallyMerged = try c.decodeIfPresent(Bool.self, forKey: .isManuallyMerged) ?? false
        isManuallyPromoted = try c.decodeIfPresent(Bool.self, forKey: .isManuallyPromoted) ?? false
        isAIEnriched = try c.decodeIfPresent(Bool.self, forKey: .isAIEnriched) ?? false
        shipments = try c.decodeIfPresent([OrderShipment].self, forKey: .shipments) ?? []
        emails = try c.decodeIfPresent([OrderEmailEvent].self, forKey: .emails) ?? []
    }

    var emailKeys: [String] {
        emails.map(\.id)
    }

    var merchantKey: String {
        OrderAggregator.normalizeMerchantKey(merchant)
    }

    var hasSpamEmail: Bool {
        emails.contains(where: \.isFromSpam)
    }

    var primaryShipment: OrderShipment? {
        shipments.first { $0.trackingURL != nil || $0.trackingNumber != nil } ?? shipments.first
    }

    var carriers: [String] {
        Array(Set(shipments.map(\.carrier))).sorted()
    }
}

struct OrderAccountFreshness: Hashable, Sendable, Identifiable {
    var id: UUID { accountID }
    var accountID: UUID
    var accountEmail: String
    var status: String
    var complete: Bool
    var syncState: String
    var bodiesSearchable: Bool
}

enum OrdersTimeRange: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case days30 = "Past 30 days"
    case days90 = "Past 90 days"
    case year = "Past year"
    case all = "All time"

    var id: String { rawValue }

    func cutoffDate(relativeTo now: Date = Date()) -> Date? {
        switch self {
        case .days30: return now.addingTimeInterval(-30 * 86_400)
        case .days90: return now.addingTimeInterval(-90 * 86_400)
        case .year: return now.addingTimeInterval(-365 * 86_400)
        case .all: return nil
        }
    }
}

enum OrdersStatusFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "All"
    case active = "Active"
    case awaitingShipment = "Awaiting Ship"
    case inTransit = "In Transit"
    case delivered = "Delivered"
    case returnsCanceled = "Returns / Canceled"

    var id: String { rawValue }
}

struct OrderScanResult: Sendable {
    var orders: [OrderRecord]
    var accountFreshness: [OrderAccountFreshness]
    var scannedMessageCount: Int
}

// MARK: - Persistent Order List Snapshot Cache (Instant Load on Open & Tab Switch)

struct CachedOrderListSnapshot: Codable, Sendable {
    var orders: [OrderRecord]
    var updatedAt: Date
}

struct OrderListCacheStore: Sendable {
    let url: URL

    init(url: URL = Paths.orderListCacheURL) {
        self.url = url
    }

    static func cacheKey(timeRange: OrdersTimeRange, includeSpam: Bool) -> String {
        "\(timeRange.rawValue)|spam:\(includeSpam ? 1 : 0)"
    }

    func load(timeRange: OrdersTimeRange, includeSpam: Bool) -> CachedOrderListSnapshot? {
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONCoders.decoder.decode([String: CachedOrderListSnapshot].self, from: data) else {
            return nil
        }
        return dict[Self.cacheKey(timeRange: timeRange, includeSpam: includeSpam)]
    }

    func save(orders: [OrderRecord], timeRange: OrdersTimeRange, includeSpam: Bool) {
        var dict: [String: CachedOrderListSnapshot] = {
            guard let data = try? Data(contentsOf: url),
                  let existing = try? JSONCoders.decoder.decode([String: CachedOrderListSnapshot].self, from: data) else {
                return [:]
            }
            return existing
        }()
        dict[Self.cacheKey(timeRange: timeRange, includeSpam: includeSpam)] = CachedOrderListSnapshot(
            orders: orders,
            updatedAt: Date()
        )
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONCoders.encoder.encode(dict).write(to: url, options: .atomic)
    }
}

// MARK: - Manual Override Persistence (Mark Received / Reopen with LWW timestamps)

struct OrderOverrideStore: Sendable {
    let url: URL

    init(url: URL = Paths.orderOverridesURL) {
        self.url = url
    }

    func loadRecords() -> [String: OrderOverrideRecord] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        if let dict = try? JSONCoders.decoder.decode([String: OrderOverrideRecord].self, from: data) {
            return dict
        }
        // Backwards compatibility with legacy `[String]` format
        if let ids = try? JSONCoders.decoder.decode([String].self, from: data) {
            let now = Date()
            return Dictionary(uniqueKeysWithValues: ids.map {
                ($0, OrderOverrideRecord(orderID: $0, isMarkedDone: true, updatedAt: now, deviceID: "legacy"))
            })
        }
        return [:]
    }

    func saveRecords(_ records: [String: OrderOverrideRecord]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONCoders.encoder.encode(records).write(to: url, options: .atomic)
    }

    func setMarkedDone(_ orderID: String, isDone: Bool, deviceID: String) {
        var records = loadRecords()
        records[orderID] = OrderOverrideRecord(orderID: orderID, isMarkedDone: isDone, updatedAt: Date(), deviceID: deviceID)
        saveRecords(records)
    }

    func loadMarkedDone() -> Set<String> {
        Set(loadRecords().values.filter(\.isMarkedDone).map(\.orderID))
    }

    func saveMarkedDone(_ ids: Set<String>, deviceID: String = "local") {
        var records = loadRecords()
        let now = Date()
        for id in ids {
            records[id] = OrderOverrideRecord(orderID: id, isMarkedDone: true, updatedAt: now, deviceID: deviceID)
        }
        for (id, rec) in records where rec.isMarkedDone && !ids.contains(id) {
            records[id] = OrderOverrideRecord(orderID: id, isMarkedDone: false, updatedAt: now, deviceID: deviceID)
        }
        saveRecords(records)
    }
}

// MARK: - 4-Tier Package Tracking Extractor

enum OrderTrackingExtractor {
    private struct AnchorLink {
        var href: String
        var text: String
        var label: String
    }

    private struct CarrierRule {
        let name: String
        let regex: NSRegularExpression
    }

    private static let htmlAttrBeforeEq = try! NSRegularExpression(
        pattern: #"\b(?:href|src|style|class|id|alt|title|target|rel|width|height|border|cellpadding|cellspacing|align|valign|bgcolor|color|type|name|content|itemprop|itemtype|role|aria-[a-z]+|data-[a-z0-9_-]+)$"#,
        options: [.caseInsensitive]
    )
    private static let softBreakRegex = try! NSRegularExpression(pattern: #"=\r?\n"#, options: [])
    private static let jsonLDRegex = try! NSRegularExpression(
        pattern: #"<script[^>]*type=["']application/ld\+json["'][^>]*>([\s\S]*?)</script>"#,
        options: [.caseInsensitive]
    )
    private static let microdataDeliveryRegex = try! NSRegularExpression(
        pattern: #"schema\.org/ParcelDelivery"#,
        options: [.caseInsensitive]
    )
    private static let anchorBlockRegex = try! NSRegularExpression(
        pattern: #"<a\b([^>]*)>([\s\S]*?)</a>"#,
        options: [.caseInsensitive]
    )
    private static let hrefAttrRegex = try! NSRegularExpression(
        pattern: #"\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#,
        options: [.caseInsensitive]
    )
    private static let ariaAttrRegex = try! NSRegularExpression(
        pattern: #"\b(?:aria-label|title)\s*=\s*(?:"([^"]*)"|'([^']*)')"#,
        options: [.caseInsensitive]
    )
    private static let imgAltRegex = try! NSRegularExpression(
        pattern: #"<img\b[^>]*\balt\s*=\s*(?:"([^"]*)"|'([^']*)')"#,
        options: [.caseInsensitive]
    )
    private static let styleBlockRegex = try! NSRegularExpression(
        pattern: #"<(?:style|script)[^>]*>[\s\S]*?</(?:style|script)>"#,
        options: [.caseInsensitive]
    )
    private static let htmlTagRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#, options: [])
    private static let plainURLRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s<>"'\)\]]+"#,
        options: [.caseInsensitive]
    )
    private static let awsTrackRegex = try! NSRegularExpression(
        pattern: #"awstrack\.me/L0/(https?%3A%2F%2F[^/]+)"#,
        options: [.caseInsensitive]
    )
    private static let feedbackLabelRegex = try! NSRegularExpression(
        pattern: #"\b(it was great|not so great|rate your|survey|feedback|write a review)\b"#,
        options: [.caseInsensitive]
    )
    private static let trackAnchorRegex = try! NSRegularExpression(
        pattern: #"\b(track(?:ing)?\s+(?:(?:your|my|this)\s+)?(?:package|shipment|order|delivery|parcel|item|card)|track\s+now|track\s+it|view\s+tracking|see\s+tracking|follow\s+(?:your|my)\s+(?:package|shipment|delivery)|check\s+(?:delivery|shipping)\s+status)\b|查看物流|追踪包裹|物流详情|快递追踪"#,
        options: [.caseInsensitive]
    )
    private static let noiseURLRegex = try! NSRegularExpression(
        pattern: #"(unsubscribe|optout|opt-out|privacy|terms|help\.|support\.|facebook\.com|instagram\.com|twitter\.com|x\.com|tiktok\.com|youtube\.com|pinterest\.com|linkedin\.com|mailto:|tel:|apps\.apple\.com|play\.google\.com)"#,
        options: [.caseInsensitive]
    )
    private static let noiseLabelRegex = try! NSRegularExpression(
        pattern: #"\b(unsubscribe|privacy|terms|contact\s+us|help\s+center|learn\s+more|shop\s+now|sign\s+up|download|manage\s+preferences|one\s+place\s+to\s+track)\b"#,
        options: [.caseInsensitive]
    )
    private static let digitalOnlyRegex = try! NSRegularExpression(
        pattern: #"\b(delivery\s+via\s+email|electronic\s+delivery\s+service|egift\s+card|e-gift\s+card|digital\s+delivery)\b"#,
        options: [.caseInsensitive]
    )
    private static let shippingContextRegex = try! NSRegularExpression(
        pattern: #"\b(track|tracking|shipped|shipment|carrier|ups|fedex|usps|dhl|ontrac|lasership|delivery|arriving|delayed|parcel|package)\b|快递|运单|物流|发货"#,
        options: [.caseInsensitive]
    )
    private static let textAdjacentTrackURLRegex = try! NSRegularExpression(
        pattern: #"(?:track(?:ing)?(?:\s+(?:your|my)?\s*(?:package|shipment|order|link|url))?|tracking\s*#?)[\s:]+(https?://[^\s<>"'\)\]]+)"#,
        options: [.caseInsensitive]
    )
    private static let trackingNumberAnchorRegex = try! NSRegularExpression(
        pattern: #"^(?:1Z[A-Z0-9]{16}|9[2345]\d{18,24}|TBA\d{12}|\d{12,22})$"#,
        options: [.caseInsensitive]
    )
    private static let upsNumberRegex = try! NSRegularExpression(pattern: #"\b(1Z[0-9A-Z]{16})\b"#, options: [])
    private static let tbaNumberRegex = try! NSRegularExpression(pattern: #"\b(TBA\d{12})\b"#, options: [])
    private static let uspsNumberRegex = try! NSRegularExpression(pattern: #"\b(9[2345]\d{18,24})\b"#, options: [])
    private static let contextNumberRegex = try! NSRegularExpression(
        pattern: #"(?:tracking\s*(?:number|#|no\.?|id)|waybill|运单号)[\s:#]*([A-Z0-9]{10,30})\b"#,
        options: [.caseInsensitive]
    )

    private static let carrierRules: [CarrierRule] = [
        CarrierRule(name: "UPS", regex: try! NSRegularExpression(pattern: #"(?:^|\.)ups\.com/(?:track|WebTracking)"#, options: [.caseInsensitive])),
        CarrierRule(name: "FedEx", regex: try! NSRegularExpression(pattern: #"(?:^|\.)fedex\.com/(?:fedextrack|apps/fedextrack|Tracking|wtrk)"#, options: [.caseInsensitive])),
        CarrierRule(name: "USPS", regex: try! NSRegularExpression(pattern: #"(?:^|\.)usps\.com/(?:go/TrackConfirmAction|tracking)"#, options: [.caseInsensitive])),
        CarrierRule(name: "DHL", regex: try! NSRegularExpression(pattern: #"(?:^|\.)(?:dhl\.(?:com|de)/.*track|dhlglobalmail\.com/(?:orders|tracking))"#, options: [.caseInsensitive])),
        CarrierRule(name: "OnTrac", regex: try! NSRegularExpression(pattern: #"(?:^|\.)ontrac\.com/.*track"#, options: [.caseInsensitive])),
        CarrierRule(name: "LaserShip", regex: try! NSRegularExpression(pattern: #"(?:^|\.)lasership\.com/track"#, options: [.caseInsensitive])),
        CarrierRule(name: "Amazon", regex: try! NSRegularExpression(pattern: #"(?:^|\.)amazon\.[a-z.]+/(?:gp/your-account/ship-track|progress-tracker/package|gp/css/shiptrack)"#, options: [.caseInsensitive])),
        CarrierRule(name: "AfterShip", regex: try! NSRegularExpression(pattern: #"(?:^|\.)aftership\.com/[a-z0-9_-]+/[a-z0-9]+"#, options: [.caseInsensitive])),
        CarrierRule(name: "17TRACK", regex: try! NSRegularExpression(pattern: #"(?:^|\.)17track\.net/.*nums="#, options: [.caseInsensitive])),
        CarrierRule(name: "Cainiao", regex: try! NSRegularExpression(pattern: #"(?:^|\.)(?:global\.)?cainiao\.com/.*detail"#, options: [.caseInsensitive])),
        CarrierRule(name: "SF Express", regex: try! NSRegularExpression(pattern: #"(?:^|\.)sf-express\.com/.*waybill"#, options: [.caseInsensitive])),
        CarrierRule(name: "YunExpress", regex: try! NSRegularExpression(pattern: #"(?:^|\.)yuntrack\.com/.*id="#, options: [.caseInsensitive])),
        CarrierRule(name: "Walmart", regex: try! NSRegularExpression(pattern: #"(?:^|\.)walmart\.com/orders/\d+.*track"#, options: [.caseInsensitive]))
    ]

    static func extract(from message: MailMessage) -> [ExtractedTrackingLink] {
        extract(bodyText: message.body, bodyHTML: message.bodyHTML)
    }

    static func extract(from email: OrderEmailInput) -> [ExtractedTrackingLink] {
        extract(bodyText: email.body, bodyHTML: email.bodyHTML)
    }

    /// Runs the 4-tier extractor and returns ranked, deduplicated tracking results (highest confidence first).
    static func extract(bodyText: String, bodyHTML: String?) -> [ExtractedTrackingLink] {
        let healedHTML = healQuotedPrintableSoftBreaks(bodyHTML ?? "")
        let healedText = healQuotedPrintableSoftBreaks(bodyText)
        let visibleHTML = visibleText(fromHTML: healedHTML)
        let combinedText = healedText + "\n" + visibleHTML

        // Skip pure digital deliveries (e.g., eGift cards delivered by email)
        if matches(digitalOnlyRegex, in: combinedText) {
            return []
        }

        let anchors = parseAnchors(in: healedHTML)

        let tier1 = extractTier1Schema(in: healedHTML)
        let tier2 = extractTier2CarrierURLs(anchors: anchors, bodyText: healedText)
        let tier3 = extractTier3Heuristics(anchors: anchors, bodyText: healedText, combinedText: combinedText)
        let tier4 = extractTier4Numbers(in: combinedText)

        // Merge & enrich: prefer higher-tier links, and attach tracking numbers discovered by Tier 4 to Tier 3 links if missing.
        var merged: [ExtractedTrackingLink] = []
        var seenNumbers = Set<String>()
        var seenURLs = Set<String>()

        func appendIfNew(_ item: ExtractedTrackingLink) {
            let normNum = item.trackingNumber?.uppercased()
            let normURL = item.url?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let normNum, !normNum.isEmpty, seenNumbers.contains(normNum) {
                return
            }
            if let normURL, !normURL.isEmpty, seenURLs.contains(normURL) {
                return
            }
            if let normNum, !normNum.isEmpty { seenNumbers.insert(normNum) }
            if let normURL, !normURL.isEmpty { seenURLs.insert(normURL) }
            merged.append(item)
        }

        for item in tier1 { appendIfNew(item) }
        for item in tier2 { appendIfNew(item) }

        if merged.isEmpty {
            // Enrich Tier 3 merchant links with Tier 4 tracking numbers when available
            var enrichedTier3 = tier3
            if !enrichedTier3.isEmpty, let firstNum = tier4.first {
                for i in enrichedTier3.indices where enrichedTier3[i].trackingNumber == nil {
                    enrichedTier3[i].trackingNumber = firstNum.trackingNumber
                    if enrichedTier3[i].carrier == nil {
                        enrichedTier3[i].carrier = firstNum.carrier
                    }
                    break
                }
            }
            for item in enrichedTier3 { appendIfNew(item) }
        } else {
            // Also keep Tier 3 items that carry a distinct tracking number not already captured
            for item in tier3 where item.trackingNumber != nil {
                appendIfNew(item)
            }
        }

        // Finally attach any Tier 4 tracking numbers not yet represented
        for item in tier4 {
            if let num = item.trackingNumber?.uppercased(), !seenNumbers.contains(num) {
                // If we already have a link with no tracking number (e.g. Amazon or merchant CTA) and only one link, enrich it instead of duplicating
                if merged.count == 1, merged[0].trackingNumber == nil {
                    merged[0].trackingNumber = item.trackingNumber
                    if merged[0].carrier == nil, let c = item.carrier {
                        merged[0].carrier = c
                    }
                    seenNumbers.insert(num)
                } else {
                    appendIfNew(item)
                }
            }
        }

        // Infer carrier name from body context if still nil
        let inferredCarrier = inferCarrierMention(in: combinedText)
        for i in merged.indices {
            if merged[i].carrier == nil {
                if let num = merged[i].trackingNumber, let byNum = carrierFromTrackingNumber(num) {
                    merged[i].carrier = byNum
                } else if let inferredCarrier {
                    merged[i].carrier = inferredCarrier
                }
            }
            if merged[i].url == nil, let num = merged[i].trackingNumber {
                merged[i].url = synthesizeCarrierURL(carrier: merged[i].carrier, number: num)
            }
        }

        return merged
    }

    /// Joins `=\r?\n` soft line breaks left by quoted-printable without corrupting valid HTML attributes (`href=\n"..."`).
    static func healQuotedPrintableSoftBreaks(_ text: String) -> String {
        guard text.contains("=\n") || text.contains("=\r\n") else { return text }
        let ns = text as NSString
        let matches = softBreakRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var result = ""
        result.reserveCapacity(text.count)
        var lastLoc = 0
        for match in matches {
            let loc = match.range.location
            let prefixStart = max(0, loc - 30)
            let prefix = ns.substring(with: NSRange(location: prefixStart, length: loc - prefixStart))
            let isHTMLAttr = htmlAttrBeforeEq.firstMatch(in: prefix, range: NSRange(location: 0, length: (prefix as NSString).length)) != nil
            if isHTMLAttr {
                continue
            }
            result += ns.substring(with: NSRange(location: lastLoc, length: loc - lastLoc))
            lastLoc = match.range.location + match.range.length
        }
        result += ns.substring(with: NSRange(location: lastLoc, length: ns.length - lastLoc))
        return result
    }

    static func unwrapRedirectURL(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }

        // AWS SES click wrapper: awstrack.me/L0/https:%2F%2F...
        if let m = awsTrackRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)),
           m.numberOfRanges > 1 {
            let encoded = (trimmed as NSString).substring(with: m.range(at: 1))
            if let decoded = encoded.removingPercentEncoding,
               decoded.lowercased().hasPrefix("http://") || decoded.lowercased().hasPrefix("https://") {
                return decoded
            }
        }

        // Redirect query params (Amazon gp/r.html?U=..., Walmart clickTracker?redirectUrl=..., etc.)
        if let comps = URLComponents(string: trimmed), let items = comps.queryItems {
            let redirectKeys = Set(["U", "u", "url", "redirect", "redirectUrl", "redirect_url", "target", "r", "dest", "destination", "next", "redir"])
            for item in items where redirectKeys.contains(item.name) {
                guard let val = item.value else { continue }
                let decoded = val.removingPercentEncoding ?? val
                if decoded.lowercased().hasPrefix("http://") || decoded.lowercased().hasPrefix("https://") {
                    return decoded
                }
            }
        }
        return trimmed
    }

    // MARK: Tier 1 — Schema.org JSON-LD & Microdata

    private static func extractTier1Schema(in html: String) -> [ExtractedTrackingLink] {
        guard !html.isEmpty else { return [] }
        var results: [ExtractedTrackingLink] = []
        let ns = html as NSString

        // 1a. JSON-LD
        for match in jsonLDRegex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 1 else { continue }
            let blob = decodeHTMLEntities(ns.substring(with: match.range(at: 1))).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = blob.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            walkSchemaNode(json, into: &results)
        }

        // 1b. Microdata
        if matches(microdataDeliveryRegex, in: html) {
            let urls = extractMicrodataProperty("trackingUrl", in: html)
            let nums = extractMicrodataProperty("trackingNumber", in: html)
            let carriers = extractMicrodataProperty("carrier", in: html)
            let carrier = carriers.first
            for (idx, u) in urls.enumerated() {
                let num = idx < nums.count ? nums[idx] : nums.first
                results.append(ExtractedTrackingLink(
                    carrier: carrier,
                    trackingNumber: num,
                    url: decodeHTMLEntities(u),
                    label: "ParcelDelivery",
                    source: .schemaOrg,
                    tier: 1,
                    orderIDHint: extractOrderIDFromURL(u)
                ))
            }
            if urls.isEmpty {
                for n in nums {
                    results.append(ExtractedTrackingLink(
                        carrier: carrier,
                        trackingNumber: decodeHTMLEntities(n),
                        url: nil,
                        label: "ParcelDelivery",
                        source: .schemaOrg,
                        tier: 1,
                        orderIDHint: nil
                    ))
                }
            }
        }
        return results
    }

    private static func walkSchemaNode(_ node: Any, into results: inout [ExtractedTrackingLink]) {
        if let list = node as? [Any] {
            for item in list { walkSchemaNode(item, into: &results) }
            return
        }
        guard let dict = node as? [String: Any] else { return }

        let typeField = dict["@type"]
        var types: [String] = []
        if let s = typeField as? String { types = [s] }
        else if let arr = typeField as? [String] { types = arr }

        let isParcel = types.contains { $0.lowercased().contains("parceldelivery") }
        let trackingURL = (dict["trackingUrl"] as? String) ?? (isParcel ? dict["url"] as? String : nil)
        let trackingNum = dict["trackingNumber"] as? String
        let carrierName: String? = {
            if let s = dict["carrier"] as? String { return s }
            if let c = dict["carrier"] as? [String: Any] { return c["name"] as? String }
            if let c = dict["provider"] as? [String: Any] { return c["name"] as? String }
            return nil
        }()
        let orderID: String? = {
            if let p = dict["partOfOrder"] as? [String: Any] { return p["orderNumber"] as? String }
            return dict["orderNumber"] as? String
        }()

        if isParcel || trackingURL != nil || trackingNum != nil {
            if trackingURL != nil || trackingNum != nil {
                results.append(ExtractedTrackingLink(
                    carrier: carrierName,
                    trackingNumber: trackingNum,
                    url: trackingURL,
                    label: "ParcelDelivery",
                    source: .schemaOrg,
                    tier: 1,
                    orderIDHint: orderID ?? (trackingURL.flatMap(extractOrderIDFromURL))
                ))
            }
        }

        for value in dict.values {
            if value is [String: Any] || value is [Any] {
                walkSchemaNode(value, into: &results)
            }
        }
    }

    private static func extractMicrodataProperty(_ prop: String, in html: String) -> [String] {
        let p1 = try! NSRegularExpression(
            pattern: #"itemprop=["']\#(prop)["'][^>]*(?:href|content)=["']([^"']+)["']"#,
            options: [.caseInsensitive]
        )
        let p2 = try! NSRegularExpression(
            pattern: #"(?:href|content)=["']([^"']+)["'][^>]*itemprop=["']\#(prop)["']"#,
            options: [.caseInsensitive]
        )
        var out: [String] = []
        var seen = Set<String>()
        let ns = html as NSString
        for rx in [p1, p2] {
            for m in rx.matches(in: html, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges > 1 {
                let val = ns.substring(with: m.range(at: 1))
                if seen.insert(val).inserted { out.append(val) }
            }
        }
        return out
    }

    // MARK: Tier 2 — Known Carrier & Tracking URLs

    private static func extractTier2CarrierURLs(anchors: [AnchorLink], bodyText: String) -> [ExtractedTrackingLink] {
        var hits: [ExtractedTrackingLink] = []
        var seenKeys = Set<String>()

        func consider(rawURL: String, label: String) {
            if !label.isEmpty, matches(feedbackLabelRegex, in: label) { return }
            let unwrapped = unwrapRedirectURL(rawURL)
            let candidates = unwrapped == rawURL ? [rawURL] : [unwrapped, rawURL]
            for cand in candidates {
                for rule in carrierRules {
                    if matches(rule.regex, in: cand) {
                        let num = extractTrackingNumberFromURL(cand)
                        let orderHint = extractOrderIDFromURL(cand)
                        let pathKey = URL(string: cand)?.path ?? cand
                        let dedup = "\(rule.name)|\(num ?? orderHint ?? pathKey)"
                        if seenKeys.insert(dedup).inserted {
                            hits.append(ExtractedTrackingLink(
                                carrier: rule.name,
                                trackingNumber: num,
                                url: cand,
                                label: label.isEmpty ? nil : label,
                                source: .carrierURL,
                                tier: 2,
                                orderIDHint: orderHint
                            ))
                        }
                        return
                    }
                }
            }
        }

        for a in anchors {
            consider(rawURL: a.href, label: a.label)
        }
        let nsBody = bodyText as NSString
        for m in plainURLRegex.matches(in: bodyText, range: NSRange(location: 0, length: nsBody.length)) {
            let u = nsBody.substring(with: m.range).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
            consider(rawURL: u, label: "")
        }
        return hits
    }

    // MARK: Tier 3 — Tracking CTA Anchors & Adjacent Plain-Text URLs

    private static func extractTier3Heuristics(anchors: [AnchorLink], bodyText: String, combinedText: String) -> [ExtractedTrackingLink] {
        var hits: [ExtractedTrackingLink] = []
        var seenKeys = Set<String>()
        let hasShippingContext = matches(shippingContextRegex, in: combinedText)

        for a in anchors {
            let label = a.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }
            let href = unwrapRedirectURL(a.href)
            if matches(noiseURLRegex, in: href) || matches(noiseLabelRegex, in: label) || matches(feedbackLabelRegex, in: label) {
                continue
            }
            let host = URL(string: href)?.host?.lowercased() ?? ""

            if matches(trackAnchorRegex, in: label) {
                let dedup = "\(host)|\(label.lowercased())"
                if seenKeys.insert(dedup).inserted {
                    hits.append(ExtractedTrackingLink(
                        carrier: nil,
                        trackingNumber: extractTrackingNumberFromURL(href),
                        url: href,
                        label: label,
                        source: .trackingCTA,
                        tier: 3,
                        orderIDHint: extractOrderIDFromURL(href)
                    ))
                }
            } else {
                let compact = label.replacingOccurrences(of: " ", with: "")
                if hasShippingContext, matches(trackingNumberAnchorRegex, in: compact) {
                    let dedup = "num|\(compact.uppercased())"
                    if seenKeys.insert(dedup).inserted {
                        hits.append(ExtractedTrackingLink(
                            carrier: carrierFromTrackingNumber(compact),
                            trackingNumber: compact,
                            url: href,
                            label: label,
                            source: .trackingCTA,
                            tier: 3,
                            orderIDHint: extractOrderIDFromURL(href)
                        ))
                    }
                }
            }
        }

        // Plain-text "Track package: https://..." (e.g. forwarded SMS alerts)
        let nsBody = bodyText as NSString
        for m in textAdjacentTrackURLRegex.matches(in: bodyText, range: NSRange(location: 0, length: nsBody.length)) where m.numberOfRanges > 1 {
            let raw = nsBody.substring(with: m.range(at: 1)).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
            let u = unwrapRedirectURL(raw)
            if matches(noiseURLRegex, in: u) { continue }
            let dedup = "text|\(u)"
            if seenKeys.insert(dedup).inserted {
                hits.append(ExtractedTrackingLink(
                    carrier: nil,
                    trackingNumber: extractTrackingNumberFromURL(u),
                    url: u,
                    label: "Track package",
                    source: .trackingCTA,
                    tier: 3,
                    orderIDHint: extractOrderIDFromURL(u)
                ))
            }
        }

        return hits
    }

    // MARK: Tier 4 — Standalone Tracking Numbers

    private static func extractTier4Numbers(in text: String) -> [ExtractedTrackingLink] {
        guard !text.isEmpty else { return [] }
        var hits: [ExtractedTrackingLink] = []
        var seen = Set<String>()
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)

        func add(carrier: String?, number: String) {
            let clean = number.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean.uppercased()).inserted else { return }
            hits.append(ExtractedTrackingLink(
                carrier: carrier,
                trackingNumber: clean,
                url: synthesizeCarrierURL(carrier: carrier, number: clean),
                label: nil,
                source: .trackingNumber,
                tier: 4,
                orderIDHint: nil
            ))
        }

        for m in upsNumberRegex.matches(in: text, range: full) where m.numberOfRanges > 1 {
            add(carrier: "UPS", number: ns.substring(with: m.range(at: 1)))
        }
        for m in tbaNumberRegex.matches(in: text, range: full) where m.numberOfRanges > 1 {
            add(carrier: "Amazon Logistics", number: ns.substring(with: m.range(at: 1)))
        }
        for m in uspsNumberRegex.matches(in: text, range: full) where m.numberOfRanges > 1 {
            add(carrier: "USPS", number: ns.substring(with: m.range(at: 1)))
        }
        for m in contextNumberRegex.matches(in: text, range: full) where m.numberOfRanges > 1 {
            let num = ns.substring(with: m.range(at: 1))
            if num.rangeOfCharacter(from: .decimalDigits) != nil && !num.allSatisfy(\.isLetter) {
                add(carrier: carrierFromTrackingNumber(num), number: num)
            }
        }
        return hits
    }

    // MARK: Helpers

    private static func parseAnchors(in html: String) -> [AnchorLink] {
        guard !html.isEmpty else { return [] }
        let ns = html as NSString
        var links: [AnchorLink] = []
        for m in anchorBlockRegex.matches(in: html, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges >= 3 {
            let attrStr = ns.substring(with: m.range(at: 1))
            let innerHTML = ns.substring(with: m.range(at: 2))
            let attrNS = attrStr as NSString
            guard let hm = hrefAttrRegex.firstMatch(in: attrStr, range: NSRange(location: 0, length: attrNS.length)) else { continue }
            var href = ""
            for g in 1...3 where g < hm.numberOfRanges && hm.range(at: g).location != NSNotFound {
                href = attrNS.substring(with: hm.range(at: g))
                break
            }
            href = decodeHTMLEntities(href).trimmingCharacters(in: .whitespacesAndNewlines)
            guard href.lowercased().hasPrefix("http://") || href.lowercased().hasPrefix("https://") else { continue }

            let text = collapseWhitespace(decodeHTMLEntities(stripTags(innerHTML)))
            var label = text
            if label.isEmpty, let am = ariaAttrRegex.firstMatch(in: attrStr, range: NSRange(location: 0, length: attrNS.length)) {
                for g in 1...2 where g < am.numberOfRanges && am.range(at: g).location != NSNotFound {
                    label = collapseWhitespace(decodeHTMLEntities(attrNS.substring(with: am.range(at: g))))
                    break
                }
            }
            if label.isEmpty, let im = imgAltRegex.firstMatch(in: innerHTML, range: NSRange(location: 0, length: (innerHTML as NSString).length)) {
                let innerNS = innerHTML as NSString
                for g in 1...2 where g < im.numberOfRanges && im.range(at: g).location != NSNotFound {
                    label = collapseWhitespace(decodeHTMLEntities(innerNS.substring(with: im.range(at: g))))
                    break
                }
            }
            links.append(AnchorLink(href: href, text: text, label: label))
        }
        return links
    }

    static func visibleText(fromHTML html: String) -> String {
        guard !html.isEmpty else { return "" }
        let noStyle = styleBlockRegex.stringByReplacingMatches(in: html, range: NSRange(location: 0, length: (html as NSString).length), withTemplate: " ")
        return collapseWhitespace(decodeHTMLEntities(stripTags(noStyle)))
    }

    private static func stripTags(_ s: String) -> String {
        htmlTagRegex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: " ")
    }

    private static func collapseWhitespace(_ s: String) -> String {
        s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func decodeHTMLEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#x2F;", with: "/")
    }

    private static func extractTrackingNumberFromURL(_ urlString: String) -> String? {
        guard let comps = URLComponents(string: urlString), let items = comps.queryItems else { return nil }
        let keys = Set(["trackNums", "tracknumbers", "trackingnumber", "trackingNumber", "trknbr", "tLabels", "tracking_number", "nums", "tracknum"])
        for item in items where keys.contains(item.name) {
            if let val = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                return val
            }
        }
        return nil
    }

    static func extractOrderIDFromURL(_ urlString: String) -> String? {
        guard let comps = URLComponents(string: urlString), let items = comps.queryItems else { return nil }
        let keys = Set(["orderId", "orderID", "order_id", "oid"])
        for item in items where keys.contains(item.name) {
            if let val = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                return val
            }
        }
        return nil
    }

    static func carrierFromTrackingNumber(_ number: String) -> String? {
        let up = number.uppercased()
        if up.hasPrefix("1Z") && up.count == 18 { return "UPS" }
        if up.hasPrefix("TBA") && up.count == 15 { return "Amazon Logistics" }
        if up.count >= 20 && up.count <= 26 && (up.hasPrefix("92") || up.hasPrefix("93") || up.hasPrefix("94") || up.hasPrefix("95")) && up.allSatisfy(\.isNumber) {
            return "USPS"
        }
        return nil
    }

    private static func inferCarrierMention(in text: String) -> String? {
        let lower = text.lowercased()
        if lower.contains("fedex") { return "FedEx" }
        if lower.contains("ups ") || lower.contains("ups ground") || lower.contains("ups next day") { return "UPS" }
        if lower.contains("usps") || lower.contains("postal service") { return "USPS" }
        if lower.contains("dhl") { return "DHL" }
        if lower.contains("ontrac") { return "OnTrac" }
        if lower.contains("lasership") { return "LaserShip" }
        if lower.contains("cainiao") || text.contains("菜鸟") { return "Cainiao" }
        if lower.contains("sf express") || text.contains("顺丰") { return "SF Express" }
        return nil
    }

    static func synthesizeCarrierURL(carrier: String?, number: String) -> String? {
        guard let c = carrier?.lowercased() else { return nil }
        if c.contains("ups") { return "https://www.ups.com/track?tracknum=\(number)" }
        if c.contains("usps") { return "https://tools.usps.com/go/TrackConfirmAction?tLabels=\(number)" }
        if c.contains("fedex") { return "https://www.fedex.com/fedextrack/?trknbr=\(number)" }
        if c.contains("dhl") { return "https://www.dhl.com/us-en/home/tracking.html?tracking-id=\(number)" }
        return nil
    }

    private static func matches(_ rx: NSRegularExpression, in text: String) -> Bool {
        rx.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }
}

// MARK: - Order Lifecycle Classifier & Aggregator

enum OrderAggregator {
    private static let promoSubjectRegex = try! NSRegularExpression(
        pattern: #"\b(\d+%\s*off|black friday|cyber monday|cyber week|holiday deals|savings|ends tomorrow|last chance|last call|best-selling|bestsellers|sale|coupon|earn\s+points|free\s+night|free\s+shipping\s+on\s+orders|save\s+\$|save\s+up\s+to|deals\s+await|delivered\s+fast|delivered\s+to\s+your\s+door|review\s+it\s+on|share\s+feedback|trade\s+confirmation|verification\s+code|login\s+code|security\s+alert|storage\s+100%|storage\s+full|pre-order\s+now|shot\s+tracking|putt\s+tracking|package\s+tracking\s+made\s+simple|thanks\s+are\s+in\s+order|complete\s+your\s+order|abandoned|data\s+request\s+confirmation|online\s+activity|fraud\s+alert|interview\s+confirmation|terms\s+of\s+use|receipt\s+preference)\b"#,
        options: [.caseInsensitive]
    )
    private static let nonPhysicalSenderRegex = try! NSRegularExpression(
        pattern: #"(uber\.com|doordash\.com|grubhub\.com|instacart\.com|olo\.com|googleplay-noreply|noreply-purchases@youtube|no_reply@email\.apple\.com|redditmail\.com|store-news@amazon\.com|amazonmusic\.com|business\.amazon\.com|email\.shop\.app|receipts\+acct_|(?:^|[@._])(?:promo|deals|news|newsletter|marketing|edm|pr)[._])"#,
        options: [.caseInsensitive]
    )
    private static let digitalOnlyBodyRegex = try! NSRegularExpression(
        pattern: #"\b(delivery\s+via\s+email|electronic\s+delivery\s+service|egift\s+card|e-gift\s+card|subscription\s+purchase|subscription\s+starts)\b"#,
        options: [.caseInsensitive]
    )
    private static let structuredHTMLOrderPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"\b(11[0-9]-\d{7}-\d{7})\b"#, options: []),
        try! NSRegularExpression(pattern: #"\b(200\d{4}-\d{8})\b"#, options: []),
        try! NSRegularExpression(pattern: #"(?:orderId|order_id)=([A-Z0-9-]{6,24})\b"#, options: [.caseInsensitive])
    ]
    private static let orderNumberPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"\b(11[0-9]-\d{7}-\d{7})\b"#, options: []),
        try! NSRegularExpression(pattern: #"\b(200\d{4}-\d{8})\b"#, options: []),
        try! NSRegularExpression(pattern: #"(?:orderId|order_id)=([A-Z0-9-]{6,24})\b"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"(?:order\s*(?:number|num|no\.?|id|#)\s*[:#]?\s*|order\s+#)([A-Z]{0,4}-?\d[A-Z0-9-]{3,22})\b"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"\border\s+([A-Z]{2,4}\d{4,12})\b"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"#(\d{5,12}(?:-\d{4,10})?)\b"#, options: [])
    ]
    private static let totalAmountRegex = try! NSRegularExpression(
        pattern: #"(?:order\s+total|shipment\s+total|grand\s+total|total)\s*[:\-]?\s*(\$\s*\d{1,5}(?:,\d{3})*(?:\.\d{2})?)"#,
        options: [.caseInsensitive]
    )
    private static let etaRegex = try! NSRegularExpression(
        pattern: #"(?:arriving\s+(?:today|tomorrow|by\s+[A-Za-z0-9, ]{3,20})|expected\s+(?:to\s+arrive|delivery)[^.\n]{0,35}|estimated\s+delivery[^.\n]{0,30}|should\s+arrive\s+by\s+[0-9:apm ]{3,12})"#,
        options: [.caseInsensitive]
    )

    private struct ClassifiedEmail {
        let input: OrderEmailInput
        var accountID: UUID { input.accountID }
        var emailKey: String { OrderAggregator.cacheKey(accountID: input.accountID, messageID: input.id) }
        let status: OrderLifecycleStatus
        let stageLabel: String
        let merchant: String
        let merchantKey: String
        let orderNumber: String?
        let itemSummary: String
        let itemSummaryKey: String
        let totalAmount: String?
        let etaText: String?
        let tracking: [ExtractedTrackingLink]
        let date: Date
        let isAIEnriched: Bool
        let isManuallyPromoted: Bool
    }

    static func cacheKey(accountID: UUID, messageID: String) -> String {
        "\(accountID.uuidString)|\(messageID)"
    }

    /// Fast header-only pre-filter used before reading `.eml` files or calling Apple Intelligence.
    static func isObviousNonOrderSummary(from: String, subject: String) -> Bool {
        let fromLower = from.lowercased()
        if matches(nonPhysicalSenderRegex, in: fromLower) {
            return true
        }
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if matches(promoSubjectRegex, in: trimmed) {
            return true
        }
        return false
    }

    private static let snippetTrackingCueRegex = try! NSRegularExpression(
        pattern: #"\b(tracking\s*(?:number|#|no\.?)|track\s+(?:your\s+)?(?:package|shipment|order)|1Z[0-9A-Z]{16}|TBA\d{12})\b"#,
        options: [.caseInsensitive]
    )

    /// Fast SQLite summary-level order pre-filter used by all-time AI backfill counting and queuing.
    /// Eliminates generic non-order confirmations (hotel, flight, bank, appointments) before spending LLM inference.
    static func isLikelyOrderSummary(from: String, subject: String, snippet: String = "") -> Bool {
        if isObviousNonOrderSummary(from: from, subject: subject) {
            return false
        }
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let subjLower = trimmed.lowercased()
        let isReply = subjLower.hasPrefix("re:") || subjLower.hasPrefix("fwd:")
        let hasTrackingSnippet = !snippet.isEmpty && matches(snippetTrackingCueRegex, in: snippet)
        if isReply && !subjLower.contains("cancel") && !snippet.lowercased().contains("order has been cancel") && !hasTrackingSnippet {
            return false
        }
        if detectLifecycleStage(subject: trimmed, from: from.lowercased(), body: snippet, tracking: []) != nil {
            return true
        }
        return hasTrackingSnippet
    }

    static func aggregate(
        emails: [OrderEmailInput],
        markedDoneIDs: Set<String> = [],
        aiCache: [String: OrderAIAnalysisRecord] = [:],
        feedback: OrderFeedbackState = .empty
    ) -> [OrderRecord] {
        let dismissedKeys = feedback.activeDismissedEmailKeys
        let ignoredSenders = feedback.activeIgnoredSenderKeys
        let promotedKeys = feedback.activePromotedEmailKeys

        // 1. Deduplicate cross-folder/cross-account identical copies & apply deterministic dismissal/promotion overrides
        var seenCopies = Set<String>()
        var classified: [ClassifiedEmail] = []

        let sortedInputs = emails.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        for input in sortedInputs {
            let emailKey = cacheKey(accountID: input.accountID, messageID: input.id)
            let isPromoted = promotedKeys.contains(emailKey)

            if !isPromoted {
                if dismissedKeys.contains(emailKey) { continue }
                if let senderKey = OrderFeedbackState.canonicalSenderKey(from: input.from),
                   ignoredSenders.contains(senderKey) {
                    continue
                }
            }

            let copyKey = "\(input.accountID.uuidString)|\(Int((input.date?.timeIntervalSince1970 ?? 0) / 60))|\(input.from.lowercased())|\(input.subject.trimmingCharacters(in: .whitespacesAndNewlines))"
            guard seenCopies.insert(copyKey).inserted else { continue }
            let rawAI = aiCache[emailKey]
            let ai = (rawAI?.extractorVersion ?? 0) >= OrderAIAnalysisRecord.currentExtractorVersion ? rawAI : nil
            if let item = classify(input, ai: ai, forceInclude: isPromoted) {
                classified.append(item)
            }
        }

        guard !classified.isEmpty else { return [] }

        // 2. Union-Find grouping across emails into order lifecycles
        let count = classified.count
        var parent = Array(0..<count)
        func find(_ x: Int) -> Int {
            var curr = x
            while parent[curr] != curr {
                parent[curr] = parent[parent[curr]]
                curr = parent[curr]
            }
            return curr
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        var byOrderNumber: [String: Int] = [:]
        var byTrackingNumber: [String: Int] = [:]
        var byThread: [String: Int] = [:]
        var byMerchantItem: [(index: Int, accountID: UUID, merchantKey: String, itemKey: String, date: Date)] = []
        var indexByEmailKey: [String: Int] = [:]

        for (i, item) in classified.enumerated() {
            indexByEmailKey[item.emailKey] = i
            if let ord = item.orderNumber, !ord.isEmpty {
                let key = "\(item.accountID.uuidString)|\(item.merchantKey)|\(normalizeToken(ord))"
                if let prev = byOrderNumber[key] { union(prev, i) } else { byOrderNumber[key] = i }

                // Also link by order number across merchants when a shipping aggregator (like ShipStation) sends the shipment email
                let looseKey = "\(item.accountID.uuidString)|ord|\(normalizeToken(ord))"
                if let prev = byOrderNumber[looseKey],
                   abs(classified[prev].date.timeIntervalSince(item.date)) < 30 * 86_400 {
                    union(prev, i)
                } else {
                    byOrderNumber[looseKey] = i
                }
            }
            for trk in item.tracking {
                if let num = trk.trackingNumber, !num.isEmpty {
                    let key = "\(item.accountID.uuidString)|trk|\(num.uppercased())"
                    if let prev = byTrackingNumber[key] { union(prev, i) } else { byTrackingNumber[key] = i }
                }
            }
            if let thread = item.input.threadID?.trimmingCharacters(in: .whitespacesAndNewlines), !thread.isEmpty {
                let key = "\(item.accountID.uuidString)|thr|\(thread)"
                if let prev = byThread[key] { union(prev, i) } else { byThread[key] = i }
            }
            if !item.itemSummaryKey.isEmpty {
                for prev in byMerchantItem where prev.accountID == item.accountID && prev.merchantKey == item.merchantKey {
                    let delta = abs(prev.date.timeIntervalSince(item.date))
                    if delta <= 21 * 86_400 && itemKeysOverlap(prev.itemKey, item.itemSummaryKey) {
                        if hasConflictingOrderIdentity(classified[prev.index], item) {
                            continue
                        }
                        union(prev.index, i)
                        break
                    }
                }
                byMerchantItem.append((i, item.accountID, item.merchantKey, item.itemSummaryKey, item.date))
            }
        }

        // Step 2b: Link status-only follow-ups (e.g. "your contacts have arrived", "Reminder for your upcoming order")
        // that lack an order number to the sole matching merchant order within 10 days on the same account.
        for (i, item) in classified.enumerated() where item.orderNumber == nil && item.tracking.allSatisfy({ $0.trackingNumber == nil }) {
            let rootI = find(i)
            var candidateRoots = Set<Int>()
            for (j, other) in classified.enumerated() where j != i {
                guard other.accountID == item.accountID,
                      other.merchantKey == item.merchantKey,
                      abs(other.date.timeIntervalSince(item.date)) <= 10 * 86_400 else { continue }
                let rootJ = find(j)
                if rootJ != rootI {
                    candidateRoots.insert(rootJ)
                }
            }
            if candidateRoots.count == 1, let target = candidateRoots.first {
                union(target, i)
            }
        }

        // Step 2c: Deterministic manual merge edges (supports cross-account & cross-sender merges)
        var manuallyMergedRoots = Set<Int>()
        var preferredTargetKeys = Set<String>()
        for merge in feedback.activeManualMerges {
            if let src = indexByEmailKey[merge.sourceEmailKey],
               let dst = indexByEmailKey[merge.targetEmailKey] {
                union(dst, src)
                preferredTargetKeys.insert(merge.targetEmailKey)
                manuallyMergedRoots.insert(find(dst))
            }
        }
        // Re-canonicalize merged root set after transitive unions
        let finalMergedRoots = Set(manuallyMergedRoots.map { find($0) })

        // 3. Build OrderRecord per group
        var groups: [Int: [ClassifiedEmail]] = [:]
        for i in 0..<count {
            groups[find(i), default: []].append(classified[i])
        }

        var orders: [OrderRecord] = []
        for (root, group) in groups {
            let newestFirst = group.sorted { $0.date > $1.date }
            let oldest = newestFirst.last!
            let newest = newestFirst.first!
            let isManuallyMerged = finalMergedRoots.contains(root)

            // Prefer target order's merchant when manually merged, otherwise prefer real merchant over aggregator
            let preferredTarget = newestFirst.first { preferredTargetKeys.contains($0.emailKey) }
            let merchant = preferredTarget?.merchant
                ?? newestFirst.first { !["shipstation", "google voice", "info", "support"].contains($0.merchantKey) }?.merchant
                ?? newest.merchant
            let merchantKey = normalizeMerchantKey(merchant)
            let orderNumber = preferredTarget?.orderNumber ?? newestFirst.compactMap(\.orderNumber).first
            let totalAmount = newestFirst.compactMap(\.totalAmount).first

            // Choose the richest item summary: prefer descriptive ordered/shipped summaries over brief delivered snippets
            let itemsSummary = chooseBestItemSummary(from: newestFirst) ?? newest.input.subject

            // Build deduplicated shipments
            let shipments = buildShipments(from: newestFirst)

            // Determine aggregate lifecycle status
            var status = resolveOrderStatus(emails: newestFirst, shipments: shipments)

            let primaryAccountID = preferredTarget?.input.accountID ?? newest.input.accountID
            let primaryAccountEmail = preferredTarget?.input.accountEmail ?? newest.input.accountEmail

            // Stable deterministic ID
            let stableID: String
            if let orderNumber, !orderNumber.isEmpty {
                stableID = "\(primaryAccountID.uuidString)|ord|\(merchantKey)|\(normalizeToken(orderNumber))"
            } else if let firstNum = shipments.compactMap(\.trackingNumber).first {
                stableID = "\(primaryAccountID.uuidString)|trk|\(firstNum.uppercased())"
            } else {
                let dayBucket = Int(oldest.date.timeIntervalSince1970 / 86_400)
                stableID = "\(primaryAccountID.uuidString)|msg|\(merchantKey)|\(dayBucket)|\(oldest.input.id)"
            }

            let emailKeys = newestFirst.map(\.emailKey)
            let manualStatus = feedback.manualStatus(forOrderID: stableID, emailKeys: emailKeys)
                ?? (markedDoneIDs.contains(stableID) ? .delivered : nil)
            if let manualStatus {
                status = manualStatus
            }
            let markedDone = (manualStatus == .delivered)

            let events: [OrderEmailEvent] = newestFirst.map { item in
                OrderEmailEvent(
                    id: item.emailKey,
                    accountID: item.input.accountID,
                    accountEmail: item.input.accountEmail,
                    messageID: item.input.id,
                    folder: item.input.mailbox ?? (item.input.isFromSpam ? "Spam" : "INBOX"),
                    isFromSpam: item.input.isFromSpam,
                    stage: item.stageLabel,
                    stageStatus: item.status,
                    subject: item.input.subject,
                    from: item.input.from,
                    date: item.date,
                    snippet: item.input.snippet,
                    tracking: item.tracking
                )
            }

            orders.append(OrderRecord(
                id: stableID,
                merchant: merchant,
                orderNumber: orderNumber,
                itemsSummary: itemsSummary,
                totalAmount: totalAmount,
                accountID: primaryAccountID,
                accountEmail: primaryAccountEmail,
                orderedAt: oldest.date,
                lastUpdatedAt: newest.date,
                status: status,
                isManuallyMarkedDone: markedDone,
                manualStatus: manualStatus,
                isManuallyMerged: isManuallyMerged,
                isManuallyPromoted: newestFirst.contains(where: \.isManuallyPromoted),
                isAIEnriched: newestFirst.contains(where: \.isAIEnriched),
                shipments: shipments,
                emails: events
            ))
        }

        return orders.sorted { $0.lastUpdatedAt > $1.lastUpdatedAt }
    }

    private static func chooseBestItemSummary(from newestFirst: [ClassifiedEmail]) -> String? {
        func score(_ item: ClassifiedEmail) -> Int {
            let text = item.itemSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return -1 }
            var s = min(text.count, 80)
            if item.isAIEnriched { s += 35 }
            // Ordered & Shipped emails typically list the actual product(s), whereas Delivered notices often shorten to a generic label
            if item.status == .ordered || item.status == .shipped { s += 20 }
            if text.count < 12 { s -= 15 }
            return s
        }
        return newestFirst
            .filter { !$0.itemSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .max(by: { score($0) < score($1) })?
            .itemSummary
    }

    // MARK: Classification & Metadata Extraction

    private static func classify(_ input: OrderEmailInput, ai: OrderAIAnalysisRecord? = nil, forceInclude: Bool = false) -> ClassifiedEmail? {
        let subject = input.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let fromLower = input.from.lowercased()
        let healedHTML = OrderTrackingExtractor.healQuotedPrintableSoftBreaks(input.bodyHTML ?? "")
        let visibleHTML = OrderTrackingExtractor.visibleText(fromHTML: healedHTML)
        let combinedBody = input.body + "\n" + visibleHTML

        // Extract tracking links first (strongest positive signal — deterministic rules only, never model-invented URLs)
        var tracking = OrderTrackingExtractor.extract(from: input)
        let hasStrongTracking = tracking.contains { $0.tier <= 2 || $0.trackingNumber != nil }

        // If AI selected a preferred tracking link index among rule-extracted candidates, promote it first.
        if let idx = ai?.selectedLinkIndex, idx >= 0, idx < tracking.count, idx != 0 {
            let chosen = tracking.remove(at: idx)
            tracking.insert(chosen, at: 0)
        }

        if !forceInclude {
            // If cached Apple Intelligence judged this is NOT a physical order (and no strong carrier tracking overrides it), suppress noise.
            if let ai, !ai.isPhysicalOrder, !hasStrongTracking {
                return nil
            }
            // Reject known non-physical / promo senders unless they carry a real physical carrier tracking number/URL
            if matches(nonPhysicalSenderRegex, in: fromLower), !hasStrongTracking {
                return nil
            }
            // Reject digital-only deliveries (eGift cards, subscriptions)
            if matches(digitalOnlyBodyRegex, in: combinedBody), !hasStrongTracking {
                return nil
            }
            // Reject obvious promotional / non-order subjects unless strong carrier tracking exists
            if matches(promoSubjectRegex, in: subject), !hasStrongTracking {
                return nil
            }
            // Skip customer service replies unless they explicitly mention cancellation
            let subjLower = subject.lowercased()
            let isReply = subjLower.hasPrefix("re:") || subjLower.hasPrefix("fwd:")
            if isReply && !subjLower.contains("cancel") && !combinedBody.lowercased().contains("order has been cancel") && tracking.isEmpty {
                return nil
            }
        }

        let ruleStage = detectLifecycleStage(subject: subject, from: fromLower, body: combinedBody, tracking: tracking)
        let resolvedStatus: OrderLifecycleStatus
        let resolvedStageLabel: String
        if let (ruleSt, ruleLbl, ruleHighConfidence) = ruleStage {
            // High-confidence deterministic subject stages (e.g. "Ordered 1 item", "Delivered", "Dropoff confirmed")
            // must not be flipped backward/sideways by a small on-device model.
            if !ruleHighConfidence, let aiStatus = ai?.status, ai?.isPhysicalOrder == true {
                resolvedStatus = aiStatus
                resolvedStageLabel = aiStatus.rawValue
            } else {
                resolvedStatus = ruleSt
                resolvedStageLabel = ruleLbl
            }
        } else if forceInclude {
            let fallbackStatus = ai?.status ?? .ordered
            resolvedStatus = fallbackStatus
            resolvedStageLabel = fallbackStatus.rawValue
        } else {
            return nil
        }

        let ruleOrderNumber = extractOrderNumber(subject: subject, body: combinedBody, rawHTML: healedHTML, tracking: tracking)
        let aiOrderNumber: String? = {
            guard let raw = nonEmpty(ai?.orderNumber), isValidOrderNumber(raw) else { return nil }
            return raw
        }()
        let orderNumber = aiOrderNumber ?? ruleOrderNumber
        let ruleTotal = extractFirstMatch(totalAmountRegex, in: combinedBody)
        let totalAmount = nonEmpty(ai?.totalAmount) ?? ruleTotal

        if !forceInclude {
            let subjLower = subject.lowercased()
            // Spam gate: messages in Spam must have concrete transactional evidence (tracking link/number, order number, or total).
            if input.isFromSpam && tracking.isEmpty && orderNumber == nil && totalAmount == nil {
                return nil
            }

            if resolvedStatus == .ordered && tracking.isEmpty && orderNumber == nil && totalAmount == nil {
                let strongOrderedSubject = subjLower.hasPrefix("ordered ")
                    || subjLower.contains("order confirmation")
                    || subjLower.contains("confirmation of your order")
                    || subjLower.contains("thank you for your order")
                    || subjLower.contains("thanks for your delivery order")
                    || subjLower.contains("we've received your order")
                    || subjLower.contains("order confirmed")
                if !strongOrderedSubject { return nil }
            }
            // Guard against vague promotional subjects like "Shipped Swiftly From local warehouses" with zero order evidence
            if resolvedStatus == .shipped && tracking.isEmpty && orderNumber == nil && totalAmount == nil {
                let strongShippedSubject = subjLower.hasPrefix("shipped:")
                    || (subjLower.hasPrefix("shipped ") && (subjLower.contains("item") || subjLower.contains("order")))
                    || subjLower.contains("has shipped")
                    || subjLower.contains("have shipped")
                    || subjLower.contains("shipping confirmation")
                    || subjLower.contains("your order is on its way")
                    || subjLower.contains("is on the way")
                    || subjLower.contains("on the move")
                    || subjLower.contains("shipment from")
                if !strongShippedSubject { return nil }
            }
        }

        let ruleMerchant = extractMerchantName(from: input.from, subject: subject, body: combinedBody)
        let rawMerchant = nonEmpty(ai?.merchant) ?? ruleMerchant
        let merchant = cleanMerchantDisplay(rawMerchant)
        let merchantKey = normalizeMerchantKey(merchant)
        let ruleItemSummary = extractItemSummary(subject: subject, merchant: merchant, snippet: input.snippet)
        let aiItemSummary = OrderAIGrounding.sanitizeItemSummary(ai?.itemsSummary)
        let itemSummary = aiItemSummary ?? ruleItemSummary
        let itemSummaryKey = normalizeItemKey(itemSummary)
        let aiETA = OrderAIGrounding.sanitizeETA(ai?.etaText)
        let etaText = aiETA ?? OrderAIGrounding.sanitizeETA(extractFirstMatch(etaRegex, in: subject + "\n" + combinedBody))

        return ClassifiedEmail(
            input: input,
            status: resolvedStatus,
            stageLabel: resolvedStageLabel,
            merchant: merchant,
            merchantKey: merchantKey,
            orderNumber: orderNumber,
            itemSummary: itemSummary,
            itemSummaryKey: itemSummaryKey,
            totalAmount: totalAmount,
            etaText: etaText,
            tracking: tracking,
            date: input.date ?? .distantPast,
            isAIEnriched: ai?.isPhysicalOrder == true,
            isManuallyPromoted: forceInclude
        )
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let trimmed = s?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Returns `(status, label, isHighConfidence)` where `isHighConfidence` indicates an unambiguous explicit subject signal.
    private static func detectLifecycleStage(
        subject: String,
        from: String,
        body: String,
        tracking: [ExtractedTrackingLink]
    ) -> (OrderLifecycleStatus, String, Bool)? {
        let s = subject.lowercased()
        let b = body.prefix(1500).lowercased()

        // Canceled
        if s.contains("item cancelled") || s.contains("order cancelled") || s.contains("order canceled")
            || s.contains("cancellation confirmed") || s.hasPrefix("canceled:") {
            return (.canceled, "Canceled", true)
        }
        if b.contains("order has been canceled") || b.contains("order has been cancelled") || b.contains("order has been cancled") {
            return (.canceled, "Canceled", true)
        }

        // Returned / Refunded
        if s.contains("refund on order") || s.contains("dropoff confirmed") || s.contains("drop off your return")
            || s.contains("return request confirmed") || s.contains("return request has been accepted")
            || s.contains("return request accepted") || s.contains("return accepted")
            || s.contains("return drop off") || s.contains("refund confirmation")
            || (s.contains("you're getting a $") && s.contains("refund")) {
            return (.returned, s.contains("refund") ? "Refunded" : "Returned", true)
        }

        // Delivered
        if s.hasPrefix("delivered") || s.contains("has been delivered") || s.contains("was delivered")
            || s.contains("have arrived") || s.contains("has arrived") || s.hasPrefix("arrived:")
            || (s.contains("delivered") && !s.contains("out for delivery") && !s.contains("delivery update") && !s.contains("delivery estimate") && !s.contains("delivery order")) {
            return (.delivered, "Delivered", true)
        }

        // Ready for Pickup
        if s.contains("ready for pick up") || s.contains("ready for pickup") {
            return (.readyForPickup, "Ready for Pickup", true)
        }

        // Delayed
        if s.contains("package is delayed") || s.contains("shipment is delayed") || s.contains("order is delayed")
            || s.contains("delivery delayed") || s.contains("delivery attempted") || s.contains("attempted delivery") {
            return (.delayed, "Delayed", true)
        }

        // Out for Delivery
        if s.contains("out for delivery") || s.contains("arriving today") || s.contains("should arrive by") || s.contains("will be delivered today") {
            return (.outForDelivery, "Out for Delivery", true)
        }

        // Shipped / In Transit (explicit subject vs tracking-only fallback)
        if s.hasPrefix("shipped:") || (s.hasPrefix("shipped ") && (s.contains("item") || s.contains("order") || !tracking.isEmpty))
            || s.contains("has shipped") || s.contains("have shipped")
            || (s.contains("order") && s.contains("shipped"))
            || s.contains("shipping confirmation") || s.contains("your order is on its way")
            || s.contains("is on the way") || s.contains("on the move")
            || s.contains("shipment from") || s.contains("已发货") || s.contains("发货通知") {
            return (.shipped, "Shipped", true)
        }
        if s.contains("on its way") || s.contains("on the way") || s.contains("delivery update")
            || s.contains("delivery estimate") || s.contains("package arriving") || !tracking.isEmpty {
            return (.shipped, "Shipped", false)
        }

        // Ordered (Awaiting shipment)
        if s.hasPrefix("ordered ") || s.contains("order confirmation") || s.contains("confirmation of your order")
            || s.contains("order confirmed") || (s.contains("confirmed") && s.contains("order"))
            || s.contains("thank you for your order") || s.contains("thanks for your order")
            || s.contains("thanks for your delivery order") || s.contains("we've received your order")
            || s.contains("order received") || s.contains("下单成功") || s.contains("订单确认") {
            return (.ordered, "Ordered", true)
        }

        return nil
    }

    private static func buildShipments(from newestFirst: [ClassifiedEmail]) -> [OrderShipment] {
        var byKey: [String: OrderShipment] = [:]
        var orderedKeys: [String] = []

        for item in newestFirst {
            for link in item.tracking {
                let carrier = link.carrier ?? item.merchant
                let key: String
                if let num = link.trackingNumber, !num.isEmpty {
                    key = "num|\(num.uppercased())"
                } else if let url = link.url, !url.isEmpty {
                    let host = URL(string: url)?.host?.lowercased() ?? url
                    key = "url|\(carrier.lowercased())|\(host)"
                } else {
                    continue
                }

                if var existing = byKey[key] {
                    // Upgrade URL/source if higher confidence (lower tier), keep newest status & ETA
                    if existing.trackingURL == nil, let u = link.url {
                        existing.trackingURL = u
                    }
                    if existing.trackingNumber == nil, let n = link.trackingNumber {
                        existing.trackingNumber = n
                    }
                    if existing.etaText == nil, let e = item.etaText {
                        existing.etaText = e
                    }
                    if item.status.progressionRank > existing.status.progressionRank {
                        existing.status = item.status
                    }
                    byKey[key] = existing
                } else {
                    let shipStatus: OrderLifecycleStatus = (item.status == .ordered) ? .shipped : item.status
                    let ship = OrderShipment(
                        id: key,
                        label: "Package",
                        carrier: carrier,
                        trackingNumber: link.trackingNumber,
                        trackingURL: link.url,
                        status: shipStatus,
                        etaText: item.etaText,
                        source: link.source,
                        lastUpdatedAt: item.date
                    )
                    byKey[key] = ship
                    orderedKeys.append(key)
                }
            }
        }

        var result = orderedKeys.compactMap { byKey[$0] }
        if result.count > 1 {
            for i in result.indices {
                result[i].label = "Package \(i + 1) of \(result.count)"
            }
        }
        return result
    }

    private static func resolveOrderStatus(emails: [ClassifiedEmail], shipments: [OrderShipment]) -> OrderLifecycleStatus {
        guard let newest = emails.first else { return .ordered }
        // If any email explicitly returned/refunded the whole order and it's the newest event
        if newest.status == .returned { return .returned }
        // If canceled and never delivered
        if emails.contains(where: { $0.status == .canceled }) && !emails.contains(where: { $0.status == .delivered }) {
            // Partial cancellation on Walmart/Amazon shouldn't mark the whole order canceled if other items shipped/delivered
            let hasOtherProgress = emails.contains { $0.status == .shipped || $0.status == .outForDelivery }
            if !hasOtherProgress { return .canceled }
        }
        // Multi-shipment: if any shipment is still actively in transit/delayed while another delivered, reflect the active one
        if shipments.count > 1 {
            if shipments.contains(where: { $0.status == .delayed }) { return .delayed }
            if shipments.contains(where: { $0.status == .outForDelivery }) { return .outForDelivery }
            if shipments.contains(where: { $0.status == .shipped }) { return .shipped }
        }
        // Otherwise take the highest progression status among non-canceled events (or newest)
        if let highest = emails.filter({ $0.status != .canceled }).max(by: { $0.status.progressionRank < $1.status.progressionRank }) {
            // If newest is delayed after shipped, surface delayed
            if newest.status == .delayed && highest.status == .shipped { return .delayed }
            return highest.status
        }
        return newest.status
    }

    static func extractMerchantName(from header: String, subject: String, body: String) -> String {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        // Extract display name before `<...>`
        if let lt = trimmed.lastIndex(of: "<") {
            var display = String(trimmed[..<lt]).trimmingCharacters(in: .whitespacesAndNewlines)
            display = display.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            let hasBrokenHeaderChars = display.contains("@") || display.contains("<") || display.contains(">") || display.contains("\"")
            let looksLikeTLDFragment = ["com", "net", "org", "co", "io"].contains(display.lowercased())
            if !display.isEmpty && !hasBrokenHeaderChars && !looksLikeTLDFragment {
                if display.lowercased() == "google voice" {
                    // Try to pull merchant prefix from SMS body ("Walmart: ...")
                    if let colon = body.firstIndex(of: ":") {
                        let prefix = String(body[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
                        let lastLine = prefix.components(separatedBy: .newlines).last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if !lastLine.isEmpty && lastLine.count <= 28 && !lastLine.contains("http") {
                            return cleanMerchantDisplay(lastLine)
                        }
                    }
                }
                return cleanMerchantDisplay(display)
            }
        }
        // Fallback to email domain (handling Hide My Email `help_at_walmart_com_...@icloud.com`)
        if let at = trimmed.lastIndex(of: "@") {
            let local = String(trimmed[..<at]).trimmingCharacters(in: CharacterSet(charactersIn: "<\"' "))
            if let range = local.range(of: "_at_", options: .caseInsensitive) {
                let rest = String(local[range.upperBound...])
                let parts = rest.split(separator: "_")
                if let first = parts.first, !first.isEmpty {
                    return cleanMerchantDisplay(first.capitalized)
                }
            }
            let dom = String(trimmed[trimmed.index(after: at)...]).trimmingCharacters(in: CharacterSet(charactersIn: ">\"' "))
            let hostParts = dom.split(separator: ".")
            if hostParts.count >= 2 {
                return cleanMerchantDisplay(String(hostParts[hostParts.count - 2]).capitalized)
            }
            return cleanMerchantDisplay(dom)
        }
        return trimmed.isEmpty ? "Unknown Merchant" : cleanMerchantDisplay(trimmed)
    }

    static func cleanMerchantDisplay(_ name: String) -> String {
        var cleaned = name.trimmingCharacters(in: CharacterSet(charactersIn: " \"'<>"))
        // If AI or header returned a bare domain/email like "return@amazon.com" or "exampleshop.com"
        if let at = cleaned.lastIndex(of: "@") {
            let dom = String(cleaned[cleaned.index(after: at)...])
            let parts = dom.split(separator: ".")
            if parts.count >= 2 {
                cleaned = String(parts[parts.count - 2]).capitalized
            }
        }
        for suffix in [" Orders", " Customer Service", " Notifications", " Support", ".com", ".net", ".org"] {
            if cleaned.lowercased().hasSuffix(suffix.lowercased()), cleaned.count > suffix.count + 2 {
                cleaned = String(cleaned.dropLast(suffix.count))
            }
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func extractOrderNumber(subject: String, body: String, rawHTML: String = "", tracking: [ExtractedTrackingLink]) -> String? {
        for t in tracking {
            if let hint = t.orderIDHint, isValidOrderNumber(hint) {
                return hint
            }
        }
        // 1. Scan visible text (subject + plain/visible body) with all order number patterns.
        // Never run generic `#\d{5,}` against raw HTML because CSS hex colors (`#333333`, `#444444`) match it.
        let bodySlice = String(body.prefix(12_000))
        let visibleSpace = subject + "\n" + bodySlice
        let visibleNS = visibleSpace as NSString
        let visibleFull = NSRange(location: 0, length: visibleNS.length)
        for rx in orderNumberPatterns {
            for m in rx.matches(in: visibleSpace, range: visibleFull) where m.numberOfRanges > 1 {
                let candidate = visibleNS.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if isValidOrderNumber(candidate) {
                    return candidate
                }
            }
        }
        // 2. Scan raw HTML only for structured order-ID formats (Amazon 11X-..., Walmart 200XXXX-..., orderId=...)
        if !rawHTML.isEmpty {
            let htmlSlice = String(rawHTML.prefix(24_000))
            let htmlNS = htmlSlice as NSString
            let htmlFull = NSRange(location: 0, length: htmlNS.length)
            for rx in structuredHTMLOrderPatterns {
                for m in rx.matches(in: htmlSlice, range: htmlFull) where m.numberOfRanges > 1 {
                    let candidate = htmlNS.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if isValidOrderNumber(candidate) {
                        return candidate
                    }
                }
            }
        }
        return nil
    }

    static func isValidOrderNumber(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 && trimmed.count <= 26 else { return false }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        guard !trimmed.contains("/") && !trimmed.contains("&") && !trimmed.contains("=") else { return false }
        let digits = trimmed.filter(\.isNumber)
        guard digits.count >= 3 else { return false }
        // Reject CSS grayscale hex / dummy repeated-digit tokens like "333333", "444444", "000000"
        if digits.count == trimmed.count && Set(digits).count == 1 {
            return false
        }
        return true
    }

    private static func extractItemSummary(subject: String, merchant: String, snippet: String) -> String {
        var s = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "Ordered ", "Shipped ", "Delivered ", "Out for delivery ", "Delivery update: ",
            "Delivery estimate update: ", "Item cancelled successfully: ", "Dropoff confirmed for ",
            "Return request confirmed for ", "Arrived: ", "Shipped: ", "Delivered: ", "OUT FOR DELIVERY: ",
            "Delivery Update: "
        ]
        for p in prefixes {
            if s.lowercased().hasPrefix(p.lowercased()) {
                s = String(s.dropFirst(p.count))
                // Strip leading "2 items: " / "1 item: "
                if let colon = s.firstIndex(of: ":"), s[..<colon].lowercased().contains("item") {
                    s = String(s[s.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                }
                break
            }
        }
        let genericSubjects = ["order confirmation", "confirmation of your order", "your order is on its way", "we've received your order!", "your order’s on the move", "your order has been delivered"]
        if genericSubjects.contains(s.lowercased()) || s.isEmpty {
            let cleanSnippet = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanSnippet.isEmpty { return String(cleanSnippet.prefix(90)) }
        }
        return s.isEmpty ? subject : s
    }

    private static func hasConflictingOrderIdentity(_ a: ClassifiedEmail, _ b: ClassifiedEmail) -> Bool {
        if let o1 = a.orderNumber, let o2 = b.orderNumber, normalizeToken(o1) != normalizeToken(o2) {
            return true
        }
        return false
    }

    static func normalizeMerchantKey(_ s: String) -> String {
        var cleaned = s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [".com", ".net", ".org", " wholesale", " boardshop", " orders", " store", " inc", " llc", " co."] {
            if cleaned.hasSuffix(suffix), cleaned.count > suffix.count + 1 {
                cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return cleaned.filter { $0.isLetter || $0.isNumber }
    }

    private static func normalizeToken(_ s: String) -> String {
        s.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func normalizeItemKey(_ s: String) -> String {
        let stop = Set(["the", "and", "more", "your", "order", "item", "items", "shipment", "from", "with", "for", "has", "been", "delivered", "shipped", "ordered", "out", "delivery", "package", "update", "confirmed", "confirmation", "shipping", "arrived", "way", "move", "thanks", "thank", "you", "are"])
        let words = s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !stop.contains($0) }
        return Array(Set(words)).sorted().prefix(5).joined(separator: " ")
    }

    private static func itemKeysOverlap(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let setA = Set(a.split(separator: " "))
        let setB = Set(b.split(separator: " "))
        guard !setA.isEmpty && !setB.isEmpty else { return false }
        let inter = setA.intersection(setB).count
        let minCount = min(setA.count, setB.count)
        return inter >= 2 || (minCount <= 2 && inter >= 1)
    }

    private static func extractFirstMatch(_ rx: NSRegularExpression, in text: String) -> String? {
        let ns = text as NSString
        guard let m = rx.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let range = m.numberOfRanges > 1 && m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range
        return ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matches(_ rx: NSRegularExpression, in text: String) -> Bool {
        rx.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }
}

// MARK: - Local Cache Retrieval Adapter

protocol OrderMailSource: Sendable {
    func fetchCandidateEmails(
        accounts: [(account: MailAccount, freshness: MailboxFreshness)],
        after: Date?,
        includeSpam: Bool,
        maxCandidates: Int
    ) throws -> (emails: [OrderEmailInput], freshness: [OrderAccountFreshness])

    func fetchCandidateEmails(
        accounts: [(account: MailAccount, freshness: MailboxFreshness)],
        after: Date?,
        includeSpam: Bool,
        maxCandidates: Int,
        promotedEmails: [OrderPromotedEmailRecord]
    ) throws -> (emails: [OrderEmailInput], freshness: [OrderAccountFreshness])
}

extension OrderMailSource {
    func fetchCandidateEmails(
        accounts: [(account: MailAccount, freshness: MailboxFreshness)],
        after: Date?,
        includeSpam: Bool,
        maxCandidates: Int,
        promotedEmails: [OrderPromotedEmailRecord]
    ) throws -> (emails: [OrderEmailInput], freshness: [OrderAccountFreshness]) {
        try fetchCandidateEmails(accounts: accounts, after: after, includeSpam: includeSpam, maxCandidates: maxCandidates)
    }
}

struct LocalOrderMailSource: OrderMailSource {
    let store: MailboxCacheStore

    init(store: MailboxCacheStore = .shared) {
        self.store = store
    }

    /// Three complementary high-recall queries (subject keywords, body order/tracking phrases, shipping sender/URLs).
    static let recallQueries: [String] = [
        #"subject:(order ordered purchase confirmation shipped shipment delivered delivery "out for delivery" "on its way" "on the way" "on the move" arriving "ready for pickup" "pick up" tracking parcel package 订单 下单 发货 快递 签收)"#,
        #"("order confirmation" OR "order number" OR "order summary" OR "order total" OR "order placed" OR "thank you for your order" OR "thanks for your order" OR "tracking number" OR "track your package" OR "track package" OR "track your order" OR "track shipment" OR "has shipped" OR "shipping confirmation" OR "shipment from")"#,
        #"(from:(orders shipping shipment tracking confirm) OR "progress-tracker" OR "fedextrack" OR "WebTracking" OR "TrackConfirmAction" OR "dhlglobalmail")"#
    ]

    func fetchCandidateEmails(
        accounts: [(account: MailAccount, freshness: MailboxFreshness)],
        after: Date?,
        includeSpam: Bool,
        maxCandidates: Int = 350
    ) throws -> (emails: [OrderEmailInput], freshness: [OrderAccountFreshness]) {
        try fetchCandidateEmails(
            accounts: accounts,
            after: after,
            includeSpam: includeSpam,
            maxCandidates: maxCandidates,
            promotedEmails: []
        )
    }

    /// Unlimited all-time SQLite summary scan for AI backfill counting and queuing.
    /// Queries each account directly via `store.searchPage` (no 100/page or 5000 total cap) and pre-filters
    /// through `OrderAggregator.isLikelyOrderSummary` so generic non-order confirmations are excluded.
    func fetchAllOrderSummaries(
        accounts: [MailAccount],
        after: Date?,
        includeSpam: Bool
    ) throws -> [MailSummary] {
        guard !accounts.isEmpty else { return [] }
        let futureCutoff = Date().addingTimeInterval(365 * 86_400)
        let parsedQueries = Self.recallQueries.compactMap { try? MailQuery.parse($0) }
        guard !parsedQueries.isEmpty else { return [] }

        var summariesByKey: [String: MailSummary] = [:]

        return try MailboxCacheStore.$currentReadLane.withValue(.background) {
            for account in accounts {
                try Task.checkCancellation()
                let folders = store.cachedFolders(accountID: account.id)
                let searchableNames = folders.compactMap { folder -> String? in
                    let kind = MailboxKind(rawValue: folder.kind) ?? MailboxMatcher.kind(ofName: folder.name)
                    if kind == .trash { return nil }
                    if !includeSpam && kind == .spam { return nil }
                    return folder.name
                }
                guard !searchableNames.isEmpty else { continue }

                for parsed in parsedQueries {
                    try Task.checkCancellation()
                    let page = store.searchPage(
                        accountID: account.id,
                        mailboxes: searchableNames,
                        query: parsed,
                        after: after,
                        before: futureCutoff,
                        startingAfter: nil,
                        limit: 50_000
                    )
                    for hit in page.hits {
                        let summary = hit.summary
                        let key = OrderAggregator.cacheKey(accountID: summary.accountID, messageID: summary.id)
                        guard summariesByKey[key] == nil else { continue }
                        if OrderAggregator.isLikelyOrderSummary(
                            from: summary.from,
                            subject: summary.subject,
                            snippet: summary.snippet
                        ) {
                            summariesByKey[key] = summary
                        }
                    }
                }
            }

            return summariesByKey.values.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        }
    }

    /// Fast SQLite-only candidate summary scan (no `.eml` disk reads) used for instant all-time AI backfill counting and uncached batch selection.
    func fetchCandidateSummaries(
        accounts: [(account: MailAccount, freshness: MailboxFreshness)],
        after: Date?,
        includeSpam: Bool,
        maxCandidates: Int = 5000
    ) throws -> (summaries: [MailSummary], freshness: [OrderAccountFreshness]) {
        guard !accounts.isEmpty else { return ([], []) }

        let updatedAccounts = accounts.map { pair in
            (account: pair.account, freshness: pair.freshness.withSyncedAt(accountID: pair.account.id, store: store))
        }

        let scopeClause = includeSpam ? " -in:trash" : " -in:trash -in:spam"
        let futureCutoff = Date().addingTimeInterval(365 * 86_400)
        var summariesByKey: [String: MailSummary] = [:]
        var freshnessByAccount: [String: OrderAccountFreshness] = [:]
        let maxPagesPerQuery = max(4, min(50, (maxCandidates + 99) / 100))

        return try MailboxCacheStore.$currentReadLane.withValue(.background) {
            for baseQuery in Self.recallQueries {
                try Task.checkCancellation()
                var cursor: LocalPagePosition? = nil
                var pages = 0
                while pages < maxPagesPerQuery && summariesByKey.count < maxCandidates {
                    try Task.checkCancellation()
                    let req = LocalSearchRequest(
                        query: baseQuery + scopeClause,
                        mailbox: "everywhere",
                        after: after,
                        before: futureCutoff,
                        limit: 100,
                        cursor: cursor
                    )
                    let resp = try LocalMailSearch.search(accounts: updatedAccounts, request: req, store: store)

                    for report in resp.accounts {
                        if let acc = updatedAccounts.first(where: { $0.account.email.lowercased() == report.account.lowercased() })?.account {
                            let entry = OrderAccountFreshness(
                                accountID: acc.id,
                                accountEmail: acc.email,
                                status: report.status,
                                complete: report.complete,
                                syncState: report.freshness.syncState,
                                bodiesSearchable: report.freshness.bodiesSearchable
                            )
                            if let existing = freshnessByAccount[report.account.lowercased()] {
                                freshnessByAccount[report.account.lowercased()] = OrderAccountFreshness(
                                    accountID: existing.accountID,
                                    accountEmail: existing.accountEmail,
                                    status: (existing.status == "not_synced" || entry.status == "not_synced") ? "not_synced" : entry.status,
                                    complete: existing.complete && entry.complete,
                                    syncState: entry.syncState,
                                    bodiesSearchable: existing.bodiesSearchable && entry.bodiesSearchable
                                )
                            } else {
                                freshnessByAccount[report.account.lowercased()] = entry
                            }
                        }
                    }

                    for summary in resp.messages {
                        if OrderAggregator.isObviousNonOrderSummary(from: summary.from, subject: summary.subject) {
                            continue
                        }
                        let key = "\(summary.accountID.uuidString)|\(summary.id)"
                        if summariesByKey[key] == nil {
                            summariesByKey[key] = summary
                        }
                    }

                    if let next = resp.nextCursor, let pos = try? LocalCursor.messagePosition(next) {
                        cursor = pos
                        pages += 1
                    } else {
                        break
                    }
                }
            }

            let sortedSummaries = summariesByKey.values.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            let freshnessList = updatedAccounts.compactMap { freshnessByAccount[$0.account.email.lowercased()] }
            return (Array(sortedSummaries.prefix(maxCandidates)), freshnessList)
        }
    }

    /// Loads full `.eml` bodies for a pre-filtered list of summaries (used by AI backfill to skip already-cached messages).
    func loadEmailInputs(
        for summaries: [MailSummary],
        accounts: [MailAccount]
    ) throws -> [OrderEmailInput] {
        let accountMap = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        return try MailboxCacheStore.$currentReadLane.withValue(.background) {
            var inputs: [OrderEmailInput] = []
            inputs.reserveCapacity(summaries.count)
            for summary in summaries {
                try Task.checkCancellation()
                if let full = store.getMessage(accountID: summary.accountID, id: summary.id) {
                    inputs.append(OrderEmailInput(message: full, snippet: summary.snippet))
                } else {
                    let emailAddr = accountMap[summary.accountID]?.email ?? summary.accountEmail
                    inputs.append(OrderEmailInput(
                        id: summary.id,
                        accountID: summary.accountID,
                        accountEmail: emailAddr,
                        threadID: summary.threadID,
                        from: summary.from,
                        subject: summary.subject,
                        date: summary.date,
                        snippet: summary.snippet,
                        body: summary.snippet,
                        bodyHTML: nil,
                        mailbox: summary.mailbox,
                        mailboxKind: summary.mailboxKind
                    ))
                }
            }
            return inputs
        }
    }

    func fetchCandidateEmails(
        accounts: [(account: MailAccount, freshness: MailboxFreshness)],
        after: Date?,
        includeSpam: Bool,
        maxCandidates: Int = 350,
        promotedEmails: [OrderPromotedEmailRecord]
    ) throws -> (emails: [OrderEmailInput], freshness: [OrderAccountFreshness]) {
        guard !accounts.isEmpty else { return ([], []) }

        let accountMap = Dictionary(uniqueKeysWithValues: accounts.map { ($0.account.id, $0.account) })
        let (summaries, freshnessList) = try fetchCandidateSummaries(
            accounts: accounts,
            after: after,
            includeSpam: includeSpam,
            maxCandidates: maxCandidates
        )
        var inputs = try loadEmailInputs(for: summaries, accounts: accounts.map(\.account))

        return MailboxCacheStore.$currentReadLane.withValue(.background) {
            // Always include manually promoted emails even if FTS recall or date range did not hit them
            var loadedKeys = Set(inputs.map { OrderAggregator.cacheKey(accountID: $0.accountID, messageID: $0.id) })
            for promo in promotedEmails where accountMap[promo.accountID] != nil {
                let key = OrderAggregator.cacheKey(accountID: promo.accountID, messageID: promo.messageID)
                guard loadedKeys.insert(key).inserted else { continue }
                if let full = store.getMessage(accountID: promo.accountID, id: promo.messageID) {
                    inputs.append(OrderEmailInput(message: full))
                }
            }
            return (inputs, freshnessList)
        }
    }
}

enum LocalOrderSearch {
    static func scan(
        accounts: [(account: MailAccount, freshness: MailboxFreshness)],
        timeRange: OrdersTimeRange,
        includeSpam: Bool,
        source: OrderMailSource = LocalOrderMailSource(),
        overrideStore: OrderOverrideStore = OrderOverrideStore(),
        feedbackStore: OrderFeedbackStore? = nil,
        aiCacheStore: OrderAICacheStore = OrderAICacheStore()
    ) throws -> OrderScanResult {
        let resolvedFeedbackStore: OrderFeedbackStore = {
            if let feedbackStore { return feedbackStore }
            if overrideStore.url == Paths.orderOverridesURL {
                return OrderFeedbackStore()
            }
            let sibling = overrideStore.url
                .deletingLastPathComponent()
                .appendingPathComponent(overrideStore.url.deletingPathExtension().lastPathComponent + "-feedback.json")
            return OrderFeedbackStore(url: sibling, legacyOverridesURL: overrideStore.url)
        }()

        let feedback = resolvedFeedbackStore.load()
        let cutoff = timeRange.cutoffDate()
        let fetched = try source.fetchCandidateEmails(
            accounts: accounts,
            after: cutoff,
            includeSpam: includeSpam,
            maxCandidates: 400,
            promotedEmails: feedback.activePromotedRecords
        )
        let markedDone = overrideStore.loadMarkedDone()
        let aiCache = aiCacheStore.loadAll()
        let orders = OrderAggregator.aggregate(
            emails: fetched.emails,
            markedDoneIDs: markedDone,
            aiCache: aiCache,
            feedback: feedback
        )
        return OrderScanResult(
            orders: orders,
            accountFreshness: fetched.freshness,
            scannedMessageCount: fetched.emails.count
        )
    }
}
