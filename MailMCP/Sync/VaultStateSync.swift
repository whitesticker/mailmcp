import CryptoKit
import Foundation

// MARK: - Synced Per-Vault State Records (Orders AI Cache + Overrides + Local Tags)

struct OrderOverrideRecord: Codable, Hashable, Sendable {
    var orderID: String
    var isMarkedDone: Bool
    var manualStatus: OrderLifecycleStatus?
    var anchorEmailKeys: [String]
    var updatedAt: Date
    var deviceID: String

    enum CodingKeys: String, CodingKey {
        case orderID, isMarkedDone, manualStatus, anchorEmailKeys, updatedAt, deviceID
    }

    init(
        orderID: String,
        isMarkedDone: Bool,
        manualStatus: OrderLifecycleStatus? = nil,
        anchorEmailKeys: [String] = [],
        updatedAt: Date,
        deviceID: String
    ) {
        self.orderID = orderID
        self.isMarkedDone = isMarkedDone
        self.manualStatus = manualStatus ?? (isMarkedDone ? .delivered : nil)
        self.anchorEmailKeys = anchorEmailKeys
        self.updatedAt = updatedAt
        self.deviceID = deviceID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        orderID = try c.decode(String.self, forKey: .orderID)
        isMarkedDone = try c.decodeIfPresent(Bool.self, forKey: .isMarkedDone) ?? false
        manualStatus = try c.decodeIfPresent(OrderLifecycleStatus.self, forKey: .manualStatus)
        anchorEmailKeys = try c.decodeIfPresent([String].self, forKey: .anchorEmailKeys) ?? []
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        deviceID = try c.decodeIfPresent(String.self, forKey: .deviceID) ?? "legacy"
    }

    var effectiveManualStatus: OrderLifecycleStatus? {
        if let manualStatus { return manualStatus }
        return isMarkedDone ? .delivered : nil
    }
}

struct OrderDismissedEmailRecord: Codable, Hashable, Sendable {
    var emailKey: String
    var isDismissed: Bool
    var merchantHint: String?
    var subjectHint: String?
    var updatedAt: Date
    var deviceID: String
}

struct OrderIgnoredSenderRecord: Codable, Hashable, Sendable {
    var senderKey: String
    var displaySender: String
    var isIgnored: Bool
    var updatedAt: Date
    var deviceID: String
}

struct OrderPromotedEmailRecord: Codable, Hashable, Sendable {
    var emailKey: String
    var accountID: UUID
    var messageID: String
    var isPromoted: Bool
    var targetAnchorEmailKey: String?
    var updatedAt: Date
    var deviceID: String
}

struct OrderManualMergeRecord: Codable, Hashable, Sendable {
    var pairKey: String
    var sourceEmailKey: String
    var targetEmailKey: String
    var isMerged: Bool
    var updatedAt: Date
    var deviceID: String

    static func canonicalPairKey(_ a: String, _ b: String) -> String {
        a <= b ? "\(a)||\(b)" : "\(b)||\(a)"
    }
}

/// Complete deterministic user feedback / curation state for Orders & Packages.
struct OrderFeedbackState: Codable, Equatable, Sendable {
    var statusOverrides: [String: OrderOverrideRecord] = [:]
    var dismissedEmails: [String: OrderDismissedEmailRecord] = [:]
    var ignoredSenders: [String: OrderIgnoredSenderRecord] = [:]
    var promotedEmails: [String: OrderPromotedEmailRecord] = [:]
    var manualMerges: [String: OrderManualMergeRecord] = [:]

    static let empty = OrderFeedbackState()

    var activeDismissedEmailKeys: Set<String> {
        Set(dismissedEmails.values.filter(\.isDismissed).map(\.emailKey))
    }

    var activeIgnoredSenderKeys: Set<String> {
        Set(ignoredSenders.values.filter(\.isIgnored).map(\.senderKey))
    }

    var activeIgnoredSenders: [OrderIgnoredSenderRecord] {
        ignoredSenders.values.filter(\.isIgnored).sorted { $0.updatedAt > $1.updatedAt }
    }

    var activeDismissedEmails: [OrderDismissedEmailRecord] {
        dismissedEmails.values.filter(\.isDismissed).sorted { $0.updatedAt > $1.updatedAt }
    }

    var activePromotedRecords: [OrderPromotedEmailRecord] {
        promotedEmails.values.filter(\.isPromoted)
    }

    var activePromotedEmailKeys: Set<String> {
        Set(activePromotedRecords.map(\.emailKey))
    }

    var activeManualMerges: [OrderManualMergeRecord] {
        manualMerges.values.filter(\.isMerged)
    }

    /// Resolves the manual status override for an order, matching by `orderID` or any of its `emailKeys` (newest wins).
    func manualStatus(forOrderID orderID: String, emailKeys: [String]) -> OrderLifecycleStatus? {
        let keySet = Set(emailKeys)
        var best: OrderOverrideRecord?
        if let direct = statusOverrides[orderID] {
            best = direct
        }
        for rec in statusOverrides.values {
            if rec.orderID == orderID || (!rec.anchorEmailKeys.isEmpty && !keySet.isDisjoint(with: rec.anchorEmailKeys)) {
                if let existing = best {
                    if VaultStateMerger.isNewer(rec, than: existing) { best = rec }
                } else {
                    best = rec
                }
            }
        }
        return best?.effectiveManualStatus
    }

    /// Extracts a safe per-sender match key from a `From:` header.
    /// Always matches the exact email address (so Hide My Email `@icloud.com` aliases never block all of `icloud.com`).
    static func canonicalSenderKey(from header: String) -> String? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let lt = trimmed.lastIndex(of: "<"),
           let gt = trimmed[lt...].firstIndex(of: ">") {
            let inside = trimmed[trimmed.index(after: lt)..<gt]
                .trimmingCharacters(in: CharacterSet(charactersIn: " \"'<>"))
                .lowercased()
            if inside.contains("@") { return inside }
        }
        for token in trimmed.components(separatedBy: .whitespacesAndNewlines) {
            let cleaned = token.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"',;()")).lowercased()
            if cleaned.contains("@") { return cleaned }
        }
        let fallback = trimmed.lowercased()
        return fallback.isEmpty ? nil : "name:\(fallback)"
    }
}

struct OrderAIAnalysisRecord: Codable, Hashable, Sendable {
    static let currentExtractorVersion = 2

    /// Stable key: `<accountID>|<messageID>` (or content key).
    var key: String
    var accountID: UUID
    var messageID: String
    var extractorVersion: Int
    var isPhysicalOrder: Bool
    var merchant: String?
    var orderNumber: String?
    var itemsSummary: String?
    var totalAmount: String?
    var status: OrderLifecycleStatus?
    var etaText: String?
    /// Index into rule-extracted tracking links (`OrderTrackingExtractor.extract`), never a model-invented URL.
    var selectedLinkIndex: Int?
    var updatedAt: Date
    var deviceID: String
}

struct SyncedTagDefinition: Codable, Hashable, Sendable {
    var key: String
    var name: String
    var color: String?
    var updatedAt: Date
    var deleted: Bool
    var deviceID: String
}

struct SyncedMessageTag: Codable, Hashable, Sendable {
    var accountID: String
    var contentKey: String
    var tagKey: String
    var source: String
    var updatedAt: Date
    var deleted: Bool
    var deviceID: String

    var compositeKey: String { "\(accountID)|\(contentKey)|\(tagKey)" }
}

struct SyncedThreadTag: Codable, Hashable, Sendable {
    var accountID: String
    var threadKey: String
    var tagKey: String
    var source: String
    var updatedAt: Date
    var deleted: Bool
    var deviceID: String

    var compositeKey: String { "\(accountID)|\(threadKey)|\(tagKey)" }
}

/// One device's complete lightweight syncable state for a single Vault.
/// Written to `<vaultSyncFolder>/state/device-<deviceID>.enc` (encrypted with VaultCrypto).
struct DeviceStateSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2

    var schemaVersion: Int = currentSchemaVersion
    var vaultID: UUID
    var deviceID: String
    var updatedAt: Date
    var orderOverrides: [String: OrderOverrideRecord] = [:]
    var dismissedEmails: [String: OrderDismissedEmailRecord] = [:]
    var ignoredSenders: [String: OrderIgnoredSenderRecord] = [:]
    var promotedEmails: [String: OrderPromotedEmailRecord] = [:]
    var manualMerges: [String: OrderManualMergeRecord] = [:]
    var orderAnalyses: [String: OrderAIAnalysisRecord] = [:]
    var tags: [String: SyncedTagDefinition] = [:]
    var messageTags: [String: SyncedMessageTag] = [:]
    var threadTags: [String: SyncedThreadTag] = [:]

    enum CodingKeys: String, CodingKey {
        case schemaVersion, vaultID, deviceID, updatedAt
        case orderOverrides, dismissedEmails, ignoredSenders, promotedEmails, manualMerges
        case orderAnalyses, tags, messageTags, threadTags
    }

    init(
        schemaVersion: Int = currentSchemaVersion,
        vaultID: UUID,
        deviceID: String,
        updatedAt: Date,
        orderOverrides: [String: OrderOverrideRecord] = [:],
        dismissedEmails: [String: OrderDismissedEmailRecord] = [:],
        ignoredSenders: [String: OrderIgnoredSenderRecord] = [:],
        promotedEmails: [String: OrderPromotedEmailRecord] = [:],
        manualMerges: [String: OrderManualMergeRecord] = [:],
        orderAnalyses: [String: OrderAIAnalysisRecord] = [:],
        tags: [String: SyncedTagDefinition] = [:],
        messageTags: [String: SyncedMessageTag] = [:],
        threadTags: [String: SyncedThreadTag] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.vaultID = vaultID
        self.deviceID = deviceID
        self.updatedAt = updatedAt
        self.orderOverrides = orderOverrides
        self.dismissedEmails = dismissedEmails
        self.ignoredSenders = ignoredSenders
        self.promotedEmails = promotedEmails
        self.manualMerges = manualMerges
        self.orderAnalyses = orderAnalyses
        self.tags = tags
        self.messageTags = messageTags
        self.threadTags = threadTags
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        vaultID = try c.decode(UUID.self, forKey: .vaultID)
        deviceID = try c.decode(String.self, forKey: .deviceID)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        orderOverrides = try c.decodeIfPresent([String: OrderOverrideRecord].self, forKey: .orderOverrides) ?? [:]
        dismissedEmails = try c.decodeIfPresent([String: OrderDismissedEmailRecord].self, forKey: .dismissedEmails) ?? [:]
        ignoredSenders = try c.decodeIfPresent([String: OrderIgnoredSenderRecord].self, forKey: .ignoredSenders) ?? [:]
        promotedEmails = try c.decodeIfPresent([String: OrderPromotedEmailRecord].self, forKey: .promotedEmails) ?? [:]
        manualMerges = try c.decodeIfPresent([String: OrderManualMergeRecord].self, forKey: .manualMerges) ?? [:]
        orderAnalyses = try c.decodeIfPresent([String: OrderAIAnalysisRecord].self, forKey: .orderAnalyses) ?? [:]
        tags = try c.decodeIfPresent([String: SyncedTagDefinition].self, forKey: .tags) ?? [:]
        messageTags = try c.decodeIfPresent([String: SyncedMessageTag].self, forKey: .messageTags) ?? [:]
        threadTags = try c.decodeIfPresent([String: SyncedThreadTag].self, forKey: .threadTags) ?? [:]
    }
}

struct VaultStateSyncReadResult: Sendable {
    var merged: DeviceStateSnapshot?
    var deviceFilesRead: Int
    var skippedFiles: Int
}

struct VaultStateSyncSummary: Equatable, Sendable {
    var deviceFilesRead: Int
    var skippedFiles: Int
    var mergedOverrides: Int
    var mergedAnalyses: Int
    var mergedTags: Int
    var syncedAt: Date
}

// MARK: - Local Order Feedback Store (Unified Overrides, Dismissals, Merges, Promotions)

struct OrderFeedbackStore: Sendable {
    let url: URL
    let legacyOverridesURL: URL?

    init(
        url: URL = Paths.orderFeedbackURL,
        legacyOverridesURL: URL? = Paths.orderOverridesURL
    ) {
        self.url = url
        self.legacyOverridesURL = legacyOverridesURL
    }

    func load() -> OrderFeedbackState {
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONCoders.decoder.decode(OrderFeedbackState.self, from: data) {
            return decoded
        }
        // Migrate legacy order-overrides.json on first load
        if let legacyURL = legacyOverridesURL {
            let legacy = OrderOverrideStore(url: legacyURL).loadRecords()
            if !legacy.isEmpty {
                var state = OrderFeedbackState()
                state.statusOverrides = legacy
                return state
            }
        }
        return .empty
    }

    func save(_ state: OrderFeedbackState) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONCoders.encoder.encode(state).write(to: url, options: .atomic)
        // Keep legacy overrides file mirrored when using default paths
        if let legacyURL = legacyOverridesURL {
            OrderOverrideStore(url: legacyURL).saveRecords(state.statusOverrides)
        }
    }

    func setManualStatus(
        orderID: String,
        anchorEmailKeys: [String],
        status: OrderLifecycleStatus?,
        deviceID: String
    ) {
        var state = load()
        let now = Date()
        let rec = OrderOverrideRecord(
            orderID: orderID,
            isMarkedDone: status == .delivered,
            manualStatus: status,
            anchorEmailKeys: anchorEmailKeys,
            updatedAt: now,
            deviceID: deviceID
        )
        state.statusOverrides[orderID] = rec
        // Also clear or update any stale record sharing the same anchor emails so reset works cleanly
        if status == nil, !anchorEmailKeys.isEmpty {
            let keySet = Set(anchorEmailKeys)
            for (k, existing) in state.statusOverrides where k != orderID && !keySet.isDisjoint(with: existing.anchorEmailKeys) {
                state.statusOverrides[k] = OrderOverrideRecord(
                    orderID: k,
                    isMarkedDone: false,
                    manualStatus: nil,
                    anchorEmailKeys: existing.anchorEmailKeys,
                    updatedAt: now,
                    deviceID: deviceID
                )
            }
        }
        save(state)
    }

    func dismissOrder(
        emailKeys: [String],
        merchantHint: String?,
        subjectHint: String?,
        alsoIgnoreSenders senderHeaders: [String] = [],
        deviceID: String
    ) {
        var state = load()
        let now = Date()
        for key in emailKeys {
            state.dismissedEmails[key] = OrderDismissedEmailRecord(
                emailKey: key,
                isDismissed: true,
                merchantHint: merchantHint,
                subjectHint: subjectHint,
                updatedAt: now,
                deviceID: deviceID
            )
            // If previously promoted, un-promote so dismissal wins deterministically
            if let existingPromo = state.promotedEmails[key], existingPromo.isPromoted {
                var updated = existingPromo
                updated.isPromoted = false
                updated.updatedAt = now
                updated.deviceID = deviceID
                state.promotedEmails[key] = updated
            }
        }
        for header in senderHeaders {
            if let senderKey = OrderFeedbackState.canonicalSenderKey(from: header) {
                state.ignoredSenders[senderKey] = OrderIgnoredSenderRecord(
                    senderKey: senderKey,
                    displaySender: header.trimmingCharacters(in: .whitespacesAndNewlines),
                    isIgnored: true,
                    updatedAt: now,
                    deviceID: deviceID
                )
            }
        }
        save(state)
    }

    func restoreDismissedEmail(_ emailKey: String, deviceID: String) {
        var state = load()
        guard var existing = state.dismissedEmails[emailKey] else { return }
        existing.isDismissed = false
        existing.updatedAt = Date()
        existing.deviceID = deviceID
        state.dismissedEmails[emailKey] = existing
        save(state)
    }

    func restoreAllDismissedEmails(_ emailKeys: [String], deviceID: String) {
        var state = load()
        let now = Date()
        for key in emailKeys {
            if var existing = state.dismissedEmails[key] {
                existing.isDismissed = false
                existing.updatedAt = now
                existing.deviceID = deviceID
                state.dismissedEmails[key] = existing
            }
        }
        save(state)
    }

    func unignoreSender(_ senderKey: String, deviceID: String) {
        var state = load()
        guard var existing = state.ignoredSenders[senderKey] else { return }
        existing.isIgnored = false
        existing.updatedAt = Date()
        existing.deviceID = deviceID
        state.ignoredSenders[senderKey] = existing
        save(state)
    }

    func promoteEmail(
        accountID: UUID,
        messageID: String,
        targetAnchorEmailKey: String? = nil,
        deviceID: String
    ) {
        var state = load()
        let now = Date()
        let key = OrderAggregator.cacheKey(accountID: accountID, messageID: messageID)
        state.promotedEmails[key] = OrderPromotedEmailRecord(
            emailKey: key,
            accountID: accountID,
            messageID: messageID,
            isPromoted: true,
            targetAnchorEmailKey: targetAnchorEmailKey,
            updatedAt: now,
            deviceID: deviceID
        )
        // Clear any prior dismissal on this email
        if var dismissed = state.dismissedEmails[key], dismissed.isDismissed {
            dismissed.isDismissed = false
            dismissed.updatedAt = now
            dismissed.deviceID = deviceID
            state.dismissedEmails[key] = dismissed
        }
        if let targetKey = targetAnchorEmailKey, targetKey != key {
            let pairKey = OrderManualMergeRecord.canonicalPairKey(key, targetKey)
            state.manualMerges[pairKey] = OrderManualMergeRecord(
                pairKey: pairKey,
                sourceEmailKey: key,
                targetEmailKey: targetKey,
                isMerged: true,
                updatedAt: now,
                deviceID: deviceID
            )
        }
        save(state)
    }

    func mergeOrders(sourceEmailKey: String, targetEmailKey: String, deviceID: String) {
        guard sourceEmailKey != targetEmailKey else { return }
        var state = load()
        let pairKey = OrderManualMergeRecord.canonicalPairKey(sourceEmailKey, targetEmailKey)
        state.manualMerges[pairKey] = OrderManualMergeRecord(
            pairKey: pairKey,
            sourceEmailKey: sourceEmailKey,
            targetEmailKey: targetEmailKey,
            isMerged: true,
            updatedAt: Date(),
            deviceID: deviceID
        )
        save(state)
    }

    /// Removes all manual merge edges touching any email key in `emailKeys`.
    func unmergeOrder(emailKeys: [String], deviceID: String) {
        let keySet = Set(emailKeys)
        var state = load()
        let now = Date()
        var changed = false
        for (pairKey, rec) in state.manualMerges where rec.isMerged {
            if keySet.contains(rec.sourceEmailKey) || keySet.contains(rec.targetEmailKey) {
                var updated = rec
                updated.isMerged = false
                updated.updatedAt = now
                updated.deviceID = deviceID
                state.manualMerges[pairKey] = updated
                changed = true
            }
        }
        if changed { save(state) }
    }
}

// MARK: - Local Order AI Cache Store

struct OrderAICacheStore: Sendable {
    let url: URL

    init(url: URL = Paths.orderAICacheURL) {
        self.url = url
    }

    func loadAll() -> [String: OrderAIAnalysisRecord] {
        guard let data = try? Data(contentsOf: url),
              let map = try? JSONCoders.decoder.decode([String: OrderAIAnalysisRecord].self, from: data) else {
            return [:]
        }
        return map
    }

    func saveAll(_ records: [String: OrderAIAnalysisRecord]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONCoders.encoder.encode(records).write(to: url, options: .atomic)
    }

    func upsert(_ record: OrderAIAnalysisRecord) {
        var all = loadAll()
        all[record.key] = record
        saveAll(all)
    }

    func merge(_ incoming: [String: OrderAIAnalysisRecord]) -> [String: OrderAIAnalysisRecord] {
        var current = loadAll()
        var changed = false
        for (k, inc) in incoming {
            if let cur = current[k] {
                if VaultStateMerger.isNewer(inc, than: cur) {
                    current[k] = inc
                    changed = true
                }
            } else {
                current[k] = inc
                changed = true
            }
        }
        if changed {
            saveAll(current)
        }
        return current
    }
}

// MARK: - Deterministic Conflict-Free Merger (LWW + Tombstones)

enum VaultStateMerger {
    static func isNewer(_ a: OrderOverrideRecord, than b: OrderOverrideRecord) -> Bool {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.deviceID > b.deviceID
    }

    static func isNewer(_ a: OrderDismissedEmailRecord, than b: OrderDismissedEmailRecord) -> Bool {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.deviceID > b.deviceID
    }

    static func isNewer(_ a: OrderIgnoredSenderRecord, than b: OrderIgnoredSenderRecord) -> Bool {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.deviceID > b.deviceID
    }

    static func isNewer(_ a: OrderPromotedEmailRecord, than b: OrderPromotedEmailRecord) -> Bool {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.deviceID > b.deviceID
    }

    static func isNewer(_ a: OrderManualMergeRecord, than b: OrderManualMergeRecord) -> Bool {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.deviceID > b.deviceID
    }

    static func isNewer(_ a: OrderAIAnalysisRecord, than b: OrderAIAnalysisRecord) -> Bool {
        if a.extractorVersion != b.extractorVersion { return a.extractorVersion > b.extractorVersion }
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.deviceID > b.deviceID
    }

    static func isNewer(_ a: SyncedTagDefinition, than b: SyncedTagDefinition) -> Bool {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.deviceID > b.deviceID
    }

    static func isNewer(_ a: SyncedMessageTag, than b: SyncedMessageTag) -> Bool {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.deviceID > b.deviceID
    }

    static func isNewer(_ a: SyncedThreadTag, than b: SyncedThreadTag) -> Bool {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.deviceID > b.deviceID
    }

    static func merge(_ snapshots: [DeviceStateSnapshot], vaultID: UUID, localDeviceID: String) -> DeviceStateSnapshot {
        var out = DeviceStateSnapshot(
            vaultID: vaultID,
            deviceID: localDeviceID,
            updatedAt: snapshots.map(\.updatedAt).max() ?? Date()
        )
        for snap in snapshots {
            for (k, v) in snap.orderOverrides {
                if let cur = out.orderOverrides[k] {
                    if isNewer(v, than: cur) { out.orderOverrides[k] = v }
                } else {
                    out.orderOverrides[k] = v
                }
            }
            for (k, v) in snap.dismissedEmails {
                if let cur = out.dismissedEmails[k] {
                    if isNewer(v, than: cur) { out.dismissedEmails[k] = v }
                } else {
                    out.dismissedEmails[k] = v
                }
            }
            for (k, v) in snap.ignoredSenders {
                if let cur = out.ignoredSenders[k] {
                    if isNewer(v, than: cur) { out.ignoredSenders[k] = v }
                } else {
                    out.ignoredSenders[k] = v
                }
            }
            for (k, v) in snap.promotedEmails {
                if let cur = out.promotedEmails[k] {
                    if isNewer(v, than: cur) { out.promotedEmails[k] = v }
                } else {
                    out.promotedEmails[k] = v
                }
            }
            for (k, v) in snap.manualMerges {
                if let cur = out.manualMerges[k] {
                    if isNewer(v, than: cur) { out.manualMerges[k] = v }
                } else {
                    out.manualMerges[k] = v
                }
            }
            for (k, v) in snap.orderAnalyses {
                if let cur = out.orderAnalyses[k] {
                    if isNewer(v, than: cur) { out.orderAnalyses[k] = v }
                } else {
                    out.orderAnalyses[k] = v
                }
            }
            for (k, v) in snap.tags {
                if let cur = out.tags[k] {
                    if isNewer(v, than: cur) { out.tags[k] = v }
                } else {
                    out.tags[k] = v
                }
            }
            for (k, v) in snap.messageTags {
                if let cur = out.messageTags[k] {
                    if isNewer(v, than: cur) { out.messageTags[k] = v }
                } else {
                    out.messageTags[k] = v
                }
            }
            for (k, v) in snap.threadTags {
                if let cur = out.threadTags[k] {
                    if isNewer(v, than: cur) { out.threadTags[k] = v }
                } else {
                    out.threadTags[k] = v
                }
            }
        }
        return out
    }
}

// MARK: - Encrypted Per-Device iCloud State File I/O

enum VaultStateSync {
    private static let filePrefix = "device-"
    private static let fileExtension = "enc"

    private struct EncryptedStateEnvelope: Codable {
        var version: Int = 1
        var vaultID: UUID
        var deviceID: String
        var ciphertext: String
    }

    static func deviceFileURL(in stateDirectory: URL, deviceID: String) -> URL {
        let safeID = Paths.sanitizedFolderName(deviceID)
        return stateDirectory.appendingPathComponent("\(filePrefix)\(safeID).\(fileExtension)")
    }

    /// Encrypts and atomically writes this Mac's snapshot into `<vaultSyncFolder>/state/device-<deviceID>.enc`.
    @discardableResult
    static func writeSnapshot(_ snapshot: DeviceStateSnapshot, to stateDirectory: URL, key: SymmetricKey) throws -> URL {
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let plaintext = try JSONCoders.encoder.encode(snapshot)
        let sealed = try VaultCrypto.seal(plaintext: plaintext, key: key)
        let envelope = EncryptedStateEnvelope(
            vaultID: snapshot.vaultID,
            deviceID: snapshot.deviceID,
            ciphertext: sealed.base64EncodedString()
        )
        let data = try JSONCoders.encoder.encode(envelope)
        let target = deviceFileURL(in: stateDirectory, deviceID: snapshot.deviceID)
        try data.write(to: target, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        return target
    }

    /// Reads all readable `device-*.enc` files in `stateDirectory`, skips partial/corrupt cloud files, and merges them.
    static func readAndMergeSnapshots(
        in stateDirectory: URL,
        vaultID: UUID,
        localDeviceID: String,
        key: SymmetricKey
    ) -> VaultStateSyncReadResult {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: stateDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return VaultStateSyncReadResult(merged: nil, deviceFilesRead: 0, skippedFiles: 0)
        }

        let stateFiles = children.filter {
            $0.lastPathComponent.hasPrefix(filePrefix) && $0.pathExtension.lowercased() == fileExtension
        }
        var snapshots: [DeviceStateSnapshot] = []
        var skipped = 0

        for file in stateFiles {
            guard let raw = try? Data(contentsOf: file),
                  let env = try? JSONCoders.decoder.decode(EncryptedStateEnvelope.self, from: raw),
                  env.vaultID == vaultID,
                  let combined = Data(base64Encoded: env.ciphertext),
                  let plain = try? VaultCrypto.open(combined: combined, key: key),
                  let snap = try? JSONCoders.decoder.decode(DeviceStateSnapshot.self, from: plain) else {
                skipped += 1
                continue
            }
            snapshots.append(snap)
        }

        guard !snapshots.isEmpty else {
            return VaultStateSyncReadResult(merged: nil, deviceFilesRead: 0, skippedFiles: skipped)
        }
        let merged = VaultStateMerger.merge(snapshots, vaultID: vaultID, localDeviceID: localDeviceID)
        return VaultStateSyncReadResult(merged: merged, deviceFilesRead: snapshots.count, skippedFiles: skipped)
    }

    /// Full two-way sync pass for one unlocked vault: reads peer device snapshots, merges with local state,
    /// applies merged overrides/AI cache/tags locally, and writes this device's updated encrypted snapshot.
    @discardableResult
    static func syncVaultState(
        vaultID: UUID,
        accountIDs: [UUID],
        stateDirectory: URL,
        deviceID: String,
        key: SymmetricKey,
        cacheStore: MailboxCacheStore = .shared,
        overrideStore: OrderOverrideStore = OrderOverrideStore(),
        feedbackStore: OrderFeedbackStore? = nil,
        aiCacheStore: OrderAICacheStore = OrderAICacheStore()
    ) throws -> VaultStateSyncSummary {
        let now = Date()
        let accountIDStrings = Set(accountIDs.map(\.uuidString))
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

        // 1. Gather local state for this vault's accounts
        let localFeedback = resolvedFeedbackStore.load()
        var mergedLocalOverrides = localFeedback.statusOverrides
        for (k, v) in overrideStore.loadRecords() {
            if let cur = mergedLocalOverrides[k] {
                if VaultStateMerger.isNewer(v, than: cur) { mergedLocalOverrides[k] = v }
            } else {
                mergedLocalOverrides[k] = v
            }
        }
        let localAIAll = aiCacheStore.loadAll()
        let localAIForVault = localAIAll.filter { accountIDStrings.contains($0.value.accountID.uuidString) }
        let localTags = cacheStore.exportSyncedTags(accountIDs: accountIDs, deviceID: deviceID)

        let localSnap = DeviceStateSnapshot(
            vaultID: vaultID,
            deviceID: deviceID,
            updatedAt: now,
            orderOverrides: mergedLocalOverrides,
            dismissedEmails: localFeedback.dismissedEmails,
            ignoredSenders: localFeedback.ignoredSenders,
            promotedEmails: localFeedback.promotedEmails,
            manualMerges: localFeedback.manualMerges,
            orderAnalyses: localAIForVault,
            tags: localTags.tags,
            messageTags: localTags.messageTags,
            threadTags: localTags.threadTags
        )

        // 2. Read & merge all peer snapshots from `<syncFolder>/state/device-*.enc`
        let readResult = readAndMergeSnapshots(in: stateDirectory, vaultID: vaultID, localDeviceID: deviceID, key: key)
        let snapshotsToMerge = readResult.merged.map { [localSnap, $0] } ?? [localSnap]
        let merged = VaultStateMerger.merge(snapshotsToMerge, vaultID: vaultID, localDeviceID: deviceID)

        // 3. Apply merged state back locally
        let mergedFeedback = OrderFeedbackState(
            statusOverrides: merged.orderOverrides,
            dismissedEmails: merged.dismissedEmails,
            ignoredSenders: merged.ignoredSenders,
            promotedEmails: merged.promotedEmails,
            manualMerges: merged.manualMerges
        )
        resolvedFeedbackStore.save(mergedFeedback)
        overrideStore.saveRecords(merged.orderOverrides)
        _ = aiCacheStore.merge(merged.orderAnalyses)
        cacheStore.applySyncedTags(
            tags: merged.tags,
            messageTags: merged.messageTags,
            threadTags: merged.threadTags,
            accountIDs: accountIDs
        )

        // 4. Write this device's encrypted snapshot out to iCloud folder
        var outbound = merged
        outbound.deviceID = deviceID
        outbound.updatedAt = now
        try writeSnapshot(outbound, to: stateDirectory, key: key)

        return VaultStateSyncSummary(
            deviceFilesRead: readResult.deviceFilesRead,
            skippedFiles: readResult.skippedFiles,
            mergedOverrides: merged.orderOverrides.count,
            mergedAnalyses: merged.orderAnalyses.count,
            mergedTags: merged.tags.values.filter { !$0.deleted }.count,
            syncedAt: now
        )
    }
}
