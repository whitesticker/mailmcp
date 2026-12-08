import Darwin
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Background Intelligence Settings

struct OrderIntelligenceSettings: Codable, Equatable, Sendable {
    var enabled: Bool = true
    var analyzeRecentOnOpen: Bool = true
    var backgroundBackfillEnabled: Bool = true
    var pausedUntil: Date? = nil
    var startCPUThresholdPercent: Double = 25
    var abortCPUThresholdPercent: Double = 50
    var quietDurationSeconds: TimeInterval = 60
    var recentWindowDays: Int = 30
    var maxHeavyBatchSize: Int = 40
    var maxRecentBatchSize: Int = 15

    static let `default` = OrderIntelligenceSettings()

    enum CodingKeys: String, CodingKey {
        case enabled, analyzeRecentOnOpen, backgroundBackfillEnabled, pausedUntil
        case startCPUThresholdPercent, abortCPUThresholdPercent, quietDurationSeconds
        case recentWindowDays, maxHeavyBatchSize, maxRecentBatchSize
    }

    init(
        enabled: Bool = true,
        analyzeRecentOnOpen: Bool = true,
        backgroundBackfillEnabled: Bool = true,
        pausedUntil: Date? = nil,
        startCPUThresholdPercent: Double = 25,
        abortCPUThresholdPercent: Double = 50,
        quietDurationSeconds: TimeInterval = 60,
        recentWindowDays: Int = 30,
        maxHeavyBatchSize: Int = 40,
        maxRecentBatchSize: Int = 15
    ) {
        self.enabled = enabled
        self.analyzeRecentOnOpen = analyzeRecentOnOpen
        self.backgroundBackfillEnabled = backgroundBackfillEnabled
        self.pausedUntil = pausedUntil
        self.startCPUThresholdPercent = startCPUThresholdPercent
        self.abortCPUThresholdPercent = abortCPUThresholdPercent
        self.quietDurationSeconds = quietDurationSeconds
        self.recentWindowDays = recentWindowDays
        self.maxHeavyBatchSize = maxHeavyBatchSize
        self.maxRecentBatchSize = maxRecentBatchSize
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        analyzeRecentOnOpen = try c.decodeIfPresent(Bool.self, forKey: .analyzeRecentOnOpen) ?? true
        backgroundBackfillEnabled = try c.decodeIfPresent(Bool.self, forKey: .backgroundBackfillEnabled) ?? true
        pausedUntil = try c.decodeIfPresent(Date.self, forKey: .pausedUntil)
        startCPUThresholdPercent = try c.decodeIfPresent(Double.self, forKey: .startCPUThresholdPercent) ?? 25
        abortCPUThresholdPercent = try c.decodeIfPresent(Double.self, forKey: .abortCPUThresholdPercent) ?? 50
        quietDurationSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .quietDurationSeconds) ?? 60
        recentWindowDays = try c.decodeIfPresent(Int.self, forKey: .recentWindowDays) ?? 30
        maxHeavyBatchSize = try c.decodeIfPresent(Int.self, forKey: .maxHeavyBatchSize) ?? 40
        maxRecentBatchSize = try c.decodeIfPresent(Int.self, forKey: .maxRecentBatchSize) ?? 15
    }

    func isPaused(at now: Date = Date()) -> Bool {
        guard let pausedUntil else { return false }
        return pausedUntil > now
    }
}

struct OrderIntelligenceSettingsStore: Sendable {
    let url: URL

    init(url: URL = Paths.orderIntelligenceSettingsURL) {
        self.url = url
    }

    func load() -> OrderIntelligenceSettings {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONCoders.decoder.decode(OrderIntelligenceSettings.self, from: data) else {
            return .default
        }
        return decoded
    }

    func save(_ settings: OrderIntelligenceSettings) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONCoders.encoder.encode(settings).write(to: url, options: .atomic)
    }
}

// MARK: - System CPU Load Sampler & Idle Tracker (Pure Darwin, Zero Dependencies)

final class SystemCPUSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var previousTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?

    /// Samples system-wide CPU utilization `[0, 100]` since the previous call (nil on very first sample).
    func samplePercent() -> Double? {
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        var info = host_cpu_load_info_data_t()
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }

        let current = (
            user: info.cpu_ticks.0,
            system: info.cpu_ticks.1,
            idle: info.cpu_ticks.2,
            nice: info.cpu_ticks.3
        )

        lock.lock()
        let prev = previousTicks
        previousTicks = current
        lock.unlock()

        guard let prev else { return nil }
        let dUser = Double(current.user &- prev.user)
        let dSys = Double(current.system &- prev.system)
        let dIdle = Double(current.idle &- prev.idle)
        let dNice = Double(current.nice &- prev.nice)
        let total = dUser + dSys + dIdle + dNice
        guard total > 0 else { return nil }
        return max(0, min(100, ((dUser + dSys + dNice) / total) * 100.0))
    }
}

struct SystemIdleWindowTracker: Equatable, Sendable {
    var lowCPUSince: Date? = nil
    var latestCPUPercent: Double? = nil
    var isDisplayAsleepOrLocked: Bool = false

    mutating func recordSample(cpuPercent: Double, at now: Date, lowThreshold: Double) {
        latestCPUPercent = cpuPercent
        if cpuPercent <= lowThreshold {
            if lowCPUSince == nil {
                lowCPUSince = now
            }
        } else {
            lowCPUSince = nil
        }
    }

    func sustainedLowCPUSeconds(at now: Date) -> TimeInterval {
        guard let lowCPUSince else { return 0 }
        return max(0, now.timeIntervalSince(lowCPUSince))
    }
}

// MARK: - Schedule Policy (Pure & Testable)

enum OrderIntelligenceSchedulePolicy {
    /// Returns nil when background backfill may start now, or a human-readable defer reason.
    static func backfillStartDeferReason(
        settings: OrderIntelligenceSettings,
        now: Date = Date(),
        powerDeferReason: String?,
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        cpuPercent: Double?,
        isDisplayAsleepOrLocked: Bool,
        sustainedLowCPUSeconds: TimeInterval
    ) -> String? {
        guard settings.enabled else { return "Apple Intelligence is off" }
        guard settings.backgroundBackfillEnabled else { return "Background backfill is off" }
        if let until = settings.pausedUntil, until > now {
            return "Paused until \(until.formatted(date: .omitted, time: .shortened))"
        }
        if let powerDeferReason {
            return "Deferred (\(powerDeferReason))"
        }
        if thermalState == .serious || thermalState == .critical {
            return "Deferred (device is warm)"
        }
        if let cpu = cpuPercent, cpu > settings.abortCPUThresholdPercent {
            return "Waiting for idle (CPU \(Int(cpu.rounded()))%)"
        }
        if isDisplayAsleepOrLocked {
            return nil
        }
        if sustainedLowCPUSeconds >= settings.quietDurationSeconds {
            return nil
        }
        if let cpu = cpuPercent {
            if cpu <= settings.startCPUThresholdPercent {
                let remaining = max(1, Int((settings.quietDurationSeconds - sustainedLowCPUSeconds).rounded(.up)))
                return "Waiting for quiet CPU (\(Int(cpu.rounded()))%, \(remaining)s left)"
            }
            return "Waiting for low CPU (\(Int(cpu.rounded()))% > \(Int(settings.startCPUThresholdPercent))%)"
        }
        return "Monitoring system CPU…"
    }

    /// Returns nil while an active background backfill pass may keep running, or an immediate stop reason.
    static func backfillContinueDeferReason(
        settings: OrderIntelligenceSettings,
        now: Date = Date(),
        powerDeferReason: String?,
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        cpuPercent: Double?
    ) -> String? {
        guard settings.enabled else { return "Apple Intelligence is off" }
        if let until = settings.pausedUntil, until > now {
            return "Paused until \(until.formatted(date: .omitted, time: .shortened))"
        }
        if let powerDeferReason {
            return "Stopped (\(powerDeferReason))"
        }
        if thermalState == .serious || thermalState == .critical {
            return "Stopped (device is warm)"
        }
        if let cpu = cpuPercent, cpu > settings.abortCPUThresholdPercent {
            return "Stopped on CPU spike (\(Int(cpu.rounded()))%)"
        }
        return nil
    }
}

struct OrderIntelligenceBackfillStats: Equatable, Sendable {
    var totalCandidates: Int
    var analyzedCount: Int
    var remainingCount: Int
    var updatedAt: Date

    static let empty = OrderIntelligenceBackfillStats(totalCandidates: 0, analyzedCount: 0, remainingCount: 0, updatedAt: .distantPast)

    var fractionCompleted: Double {
        guard totalCandidates > 0 else { return 1.0 }
        return min(1.0, max(0.0, Double(analyzedCount) / Double(totalCandidates)))
    }
}

// MARK: - Compact Prompt Builder & Analyzer Protocol

struct OrderAIPromptInput: Sendable {
    var accountID: UUID
    var messageID: String
    var from: String
    var subject: String
    var date: Date?
    var compactBody: String
    var candidateLinks: [ExtractedTrackingLink]

    static let maxBodyCharacters = 1400

    static func build(from email: OrderEmailInput) -> OrderAIPromptInput {
        let links = OrderTrackingExtractor.extract(from: email)
        let healedHTML = OrderTrackingExtractor.healQuotedPrintableSoftBreaks(email.bodyHTML ?? "")
        let visibleHTML = OrderTrackingExtractor.visibleText(fromHTML: healedHTML)
        let rawText = email.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? visibleHTML : email.body
        let collapsed = rawText
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let compact = String(collapsed.prefix(maxBodyCharacters))
        return OrderAIPromptInput(
            accountID: email.accountID,
            messageID: email.id,
            from: email.from,
            subject: email.subject,
            date: email.date,
            compactBody: compact,
            candidateLinks: links
        )
    }

    func renderedPrompt() -> String {
        var lines: [String] = [
            "Analyze this email to determine whether it is about a real physical retail order or parcel shipment (NOT marketing promo, restaurant/food delivery, digital subscription, eGift card, or account alert).",
            "From: \(from)",
            "Subject: \(subject)"
        ]
        if let date {
            lines.append("Date: \(ISO8601DateFormatter().string(from: date))")
        }
        if !candidateLinks.isEmpty {
            lines.append("Candidate tracking links (pick the best 0-based index, or -1 if none):")
            for (idx, link) in candidateLinks.prefix(8).enumerated() {
                let carrier = link.carrier ?? "Unknown"
                let num = link.trackingNumber ?? "-"
                let label = link.label ?? "-"
                lines.append("[\(idx)] carrier=\(carrier) number=\(num) label=\(label)")
            }
        }
        lines.append("Body excerpt:")
        lines.append(compactBody)
        return lines.joined(separator: "\n")
    }
}

struct OrderSemanticOutput: Sendable, Equatable {
    var isPhysicalOrder: Bool
    var merchant: String?
    var orderNumber: String?
    var itemsSummary: String?
    var totalAmount: String?
    var status: OrderLifecycleStatus?
    var etaText: String?
    var selectedLinkIndex: Int?
}

protocol OrderSemanticAnalyzer: Sendable {
    var isAvailable: Bool { get }
    var availabilityMessage: String { get }
    func analyze(_ input: OrderAIPromptInput) async throws -> OrderSemanticOutput
}

struct UnavailableOrderAnalyzer: OrderSemanticAnalyzer {
    let reason: String
    var isAvailable: Bool { false }
    var availabilityMessage: String { reason }

    func analyze(_ input: OrderAIPromptInput) async throws -> OrderSemanticOutput {
        throw MailMCPError.invalidInput(reason)
    }
}

// MARK: - macOS 26+ On-Device Apple Intelligence Analyzer (FoundationModels)

#if canImport(FoundationModels)
@available(macOS 26.0, *)
@Generable
struct GeneratedOrderSemanticOutput {
    @Guide(description: "True ONLY if this email is a transactional physical retail order confirmation, parcel shipment or delivery update, store pickup notice, physical return, or order cancellation. False for promotions, sales, coupons, newsletters, food delivery, digital-only receipts, eGift cards, or review requests.")
    var isPhysicalOrder: Bool

    @Guide(description: "Clean merchant or store name verbatim from the email, or empty string if unknown.")
    var merchant: String

    @Guide(description: "Exact order number copied verbatim from the email without leading '#', or empty string if no order number appears in the email. Never invent or guess.")
    var orderNumber: String

    @Guide(description: "Short summary of the purchased physical items mentioned in the email (max 80 chars), or empty string if no specific items are listed.")
    var itemsSummary: String

    @Guide(description: "Actual order total paid with currency symbol only if explicitly stated as an order total, or empty string. Never extract promotional discount or savings amounts.")
    var totalAmount: String

    @Guide(description: "Lifecycle stage: strictly one of 'ordered', 'shipped', 'outForDelivery', 'delayed', 'readyForPickup', 'delivered', 'returned', 'canceled', or 'none'.")
    var stage: String

    @Guide(description: "Delivery date or arrival timeframe verbatim from the email if explicitly stated, or empty string if absent. Never guess a date.")
    var etaText: String

    @Guide(description: "0-based index of the primary package tracking link from the numbered candidate list, or -1 if none apply.")
    var selectedLinkIndex: Int
}

@available(macOS 26.0, *)
struct FoundationModelsOrderAnalyzer: OrderSemanticAnalyzer {
    var isAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability {
            return true
        }
        return false
    }

    var availabilityMessage: String {
        switch SystemLanguageModel.default.availability {
        case .available:
            return "Apple Intelligence ready (on-device)"
        case .unavailable(let reason):
            switch reason {
            case .appleIntelligenceNotEnabled:
                return "Apple Intelligence is turned off in System Settings"
            case .deviceNotEligible:
                return "This Mac does not support Apple Intelligence"
            case .modelNotReady:
                return "Apple Intelligence model is downloading or preparing"
            @unknown default:
                return "Apple Intelligence unavailable"
            }
        }
    }

    func analyze(_ input: OrderAIPromptInput) async throws -> OrderSemanticOutput {
        let session = LanguageModelSession(
            instructions: "You extract structured physical retail order and parcel delivery metadata from emails. Be strict about rejecting marketing promotions, food delivery, and digital-only receipts. Never invent tracking numbers or URLs."
        )
        let response = try await session.respond(
            to: input.renderedPrompt(),
            generating: GeneratedOrderSemanticOutput.self
        )
        let content = response.content
        let mappedStatus: OrderLifecycleStatus? = {
            switch content.stage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "ordered": return .ordered
            case "shipped": return .shipped
            case "outfordelivery", "out_for_delivery", "out for delivery": return .outForDelivery
            case "delayed": return .delayed
            case "readyforpickup", "ready_for_pickup", "ready for pickup": return .readyForPickup
            case "delivered": return .delivered
            case "returned", "refunded": return .returned
            case "canceled", "cancelled": return .canceled
            default: return nil
            }
        }()
        let validIndex: Int? = (content.selectedLinkIndex >= 0 && content.selectedLinkIndex < input.candidateLinks.count)
            ? content.selectedLinkIndex
            : nil

        return OrderSemanticOutput(
            isPhysicalOrder: content.isPhysicalOrder,
            merchant: content.merchant.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            orderNumber: content.orderNumber.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            itemsSummary: content.itemsSummary.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            totalAmount: content.totalAmount.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            status: mappedStatus,
            etaText: content.etaText.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            selectedLinkIndex: validIndex
        )
    }
}
#endif

enum OrderAnalyzerFactory {
    static func makeDefault() -> OrderSemanticAnalyzer {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return FoundationModelsOrderAnalyzer()
        }
        #endif
        return UnavailableOrderAnalyzer(reason: "Requires macOS 26 with Apple Intelligence")
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

// MARK: - Progressive Background Runner (Fast Recent Lane + Heavy-Duty Overnight Lane)

struct OrderIntelligenceRunSummary: Equatable, Sendable {
    var analyzedCount: Int
    var skippedAlreadyCached: Int
    var remainingCandidates: Int
    var deferReason: String?
}

enum OrderIntelligenceRunner {
    /// Computes how many all-time candidate summaries have been analyzed vs. remain pending (fast, no `.eml` reads).
    static func computeBackfillStats(
        summaries: [MailSummary],
        aiCacheStore: OrderAICacheStore
    ) -> (stats: OrderIntelligenceBackfillStats, pendingSummaries: [MailSummary]) {
        let existing = aiCacheStore.loadAll()
        var seen = Set<String>()
        var total = 0
        var analyzed = 0
        var pending: [MailSummary] = []
        for summary in summaries {
            if !OrderAggregator.isLikelyOrderSummary(from: summary.from, subject: summary.subject, snippet: summary.snippet) {
                continue
            }
            let key = OrderAggregator.cacheKey(accountID: summary.accountID, messageID: summary.id)
            guard seen.insert(key).inserted else { continue }
            total += 1
            if let rec = existing[key], rec.extractorVersion >= OrderAIAnalysisRecord.currentExtractorVersion {
                analyzed += 1
            } else {
                pending.append(summary)
            }
        }
        let stats = OrderIntelligenceBackfillStats(
            totalCandidates: total,
            analyzedCount: analyzed,
            remainingCount: pending.count,
            updatedAt: Date()
        )
        return (stats, pending)
    }

    /// Computes how many all-time candidate order emails have been analyzed vs. remain pending.
    static func computeBackfillStats(
        candidates: [OrderEmailInput],
        aiCacheStore: OrderAICacheStore
    ) -> OrderIntelligenceBackfillStats {
        let existing = aiCacheStore.loadAll()
        var seen = Set<String>()
        var total = 0
        var analyzed = 0
        for email in candidates {
            if OrderAggregator.isObviousNonOrderSummary(from: email.from, subject: email.subject) {
                continue
            }
            let key = OrderAggregator.cacheKey(accountID: email.accountID, messageID: email.id)
            guard seen.insert(key).inserted else { continue }
            total += 1
            if let rec = existing[key], rec.extractorVersion >= OrderAIAnalysisRecord.currentExtractorVersion {
                analyzed += 1
            }
        }
        return OrderIntelligenceBackfillStats(
            totalCandidates: total,
            analyzedCount: analyzed,
            remainingCount: max(0, total - analyzed),
            updatedAt: Date()
        )
    }

    /// Processes up to `maxBatch` uncached candidate emails, checkpointing each result into `aiCacheStore`
    /// and checking `shouldContinue()` before every email so power/CPU spikes pause cleanly.
    static func runBatch(
        candidates: [OrderEmailInput],
        deviceID: String,
        maxBatch: Int,
        analyzer: OrderSemanticAnalyzer,
        aiCacheStore: OrderAICacheStore,
        shouldContinue: @Sendable () -> String?,
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async -> OrderIntelligenceRunSummary {
        guard analyzer.isAvailable else {
            return OrderIntelligenceRunSummary(
                analyzedCount: 0,
                skippedAlreadyCached: 0,
                remainingCandidates: candidates.count,
                deferReason: analyzer.availabilityMessage
            )
        }

        let existing = aiCacheStore.loadAll()
        var pending: [OrderEmailInput] = []
        var alreadyCached = 0
        for email in candidates {
            // Skip obvious promos / food-delivery / non-physical senders before spending on-device LLM inference
            if OrderAggregator.isObviousNonOrderSummary(from: email.from, subject: email.subject) {
                continue
            }
            let key = OrderAggregator.cacheKey(accountID: email.accountID, messageID: email.id)
            if let rec = existing[key], rec.extractorVersion >= OrderAIAnalysisRecord.currentExtractorVersion {
                alreadyCached += 1
            } else {
                pending.append(email)
            }
        }

        let targetCount = min(pending.count, max(1, maxBatch))
        var analyzed = 0

        for email in pending.prefix(targetCount) {
            if Task.isCancelled {
                return OrderIntelligenceRunSummary(
                    analyzedCount: analyzed,
                    skippedAlreadyCached: alreadyCached,
                    remainingCandidates: max(0, pending.count - analyzed),
                    deferReason: "Cancelled"
                )
            }
            if let reason = shouldContinue() {
                return OrderIntelligenceRunSummary(
                    analyzedCount: analyzed,
                    skippedAlreadyCached: alreadyCached,
                    remainingCandidates: max(0, pending.count - analyzed),
                    deferReason: reason
                )
            }

            let promptInput = OrderAIPromptInput.build(from: email)
            do {
                let rawOutput = try await analyzer.analyze(promptInput)
                let output = OrderAIGrounding.sanitize(rawOutput, against: promptInput)
                let key = OrderAggregator.cacheKey(accountID: email.accountID, messageID: email.id)
                let record = OrderAIAnalysisRecord(
                    key: key,
                    accountID: email.accountID,
                    messageID: email.id,
                    extractorVersion: OrderAIAnalysisRecord.currentExtractorVersion,
                    isPhysicalOrder: output.isPhysicalOrder,
                    merchant: output.merchant,
                    orderNumber: output.orderNumber,
                    itemsSummary: output.itemsSummary,
                    totalAmount: output.totalAmount,
                    status: output.status,
                    etaText: output.etaText,
                    selectedLinkIndex: output.selectedLinkIndex,
                    updatedAt: Date(),
                    deviceID: deviceID
                )
                aiCacheStore.upsert(record)
                analyzed += 1
                onProgress?(analyzed, targetCount)
            } catch {
                // Skip individual transient model errors and continue with remaining emails
                continue
            }
        }

        return OrderIntelligenceRunSummary(
            analyzedCount: analyzed,
            skippedAlreadyCached: alreadyCached,
            remainingCandidates: max(0, pending.count - analyzed),
            deferReason: nil
        )
    }
}


// MARK: - Grounding Validator (Blocks Small-Model Hallucinations)

enum OrderAIGrounding {
    private static let promoAmountContext = try! NSRegularExpression(
        pattern: #"(?:save|up\s+to|off|discount|bonus|credit|earn)\s+[^\n.]{0,18}\$\s*\d"#,
        options: [.caseInsensitive]
    )

    private static let invalidETAValues: Set<String> = [
        "n/a", "na", "none", "null", "nil", "unknown", "tbd", "pending",
        "awaiting eta", "not specified", "not available", "unavailable",
        "delivered", "last item delivered", "delivery from store", "shipping"
    ]

    private static let invalidItemSummaries: Set<String> = [
        "n/a", "na", "none", "null", "unknown", "item", "items", "package",
        "your order", "order", "order confirmation", "shopped as ordered",
        "shipment", "delivery"
    ]

    /// Rejects placeholder ETA values and generic shipping-policy sentences produced by small models.
    static func sanitizeETA(_ raw: String?, haystack: String? = nil) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let lower = trimmed.lowercased()
        if invalidETAValues.contains(lower) { return nil }
        if trimmed.count > 44 { return nil }
        let noisyPhrases = ["typically", "business days", "just delivered", "order date:", "often sooner", "when shipped"]
        if noisyPhrases.contains(where: { lower.contains($0) }) { return nil }
        if let haystack {
            let hLower = haystack.lowercased()
            let hasDeliveryDateCue = hLower.contains("arriv") || hLower.contains("deliver") || hLower.contains("expected") || hLower.contains("estimated") || hLower.contains("eta")
            if !hasDeliveryDateCue { return nil }
        }
        return trimmed
    }

    /// Rejects generic non-item boilerplate phrases.
    static func sanitizeItemSummary(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if invalidItemSummaries.contains(trimmed.lowercased()) { return nil }
        return trimmed
    }

    /// Verifies model-extracted fields are actually grounded in the source email text.
    static func sanitize(_ output: OrderSemanticOutput, against input: OrderAIPromptInput) -> OrderSemanticOutput {
        var clean = output
        let haystack = (input.subject + "\n" + input.compactBody + "\n" + input.candidateLinks.compactMap(\.url).joined(separator: "\n"))
        let haystackAlnum = haystack.lowercased().filter { $0.isLetter || $0.isNumber }

        // 1. Order number must be a valid single-token identifier and appear verbatim (ignoring punctuation) in the email
        if let ord = clean.orderNumber {
            let norm = ord.lowercased().filter { $0.isLetter || $0.isNumber }
            if !OrderAggregator.isValidOrderNumber(ord) || !haystackAlnum.contains(norm) {
                clean.orderNumber = nil
            }
        }

        // 2. Total amount digits must appear in the email and not solely inside a promotional "save up to $X" phrase
        if let amt = clean.totalAmount {
            let digits = amt.filter { $0.isNumber || $0 == "." }
            if digits.isEmpty || !haystack.contains(digits) {
                clean.totalAmount = nil
            } else {
                let lower = haystack.lowercased()
                let promoMention = lower.contains("save up to $\(digits)") || lower.contains("up to $\(digits) off") || lower.contains("save $\(digits)")
                let orderTotalMention = lower.contains("total") || lower.contains("subtotal") || lower.contains("charged") || lower.contains("paid")
                if promoMention && !orderTotalMention {
                    clean.totalAmount = nil
                }
            }
        }

        // 3. ETA must be a real arrival timeframe, not a placeholder or shipping-policy sentence
        clean.etaText = sanitizeETA(clean.etaText, haystack: haystack)

        // 4. Filter boilerplate item summaries
        clean.itemsSummary = sanitizeItemSummary(clean.itemsSummary)

        return clean
    }
}
