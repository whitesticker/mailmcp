import Foundation
import OSLog

actor MailboxSyncCoordinator {
    static let shared = MailboxSyncCoordinator()
    /// A scheduled pass runs even with an unchanged Inbox watermark this often, to pick up changes elsewhere.
    private static let fullPassInterval: TimeInterval = 3600

    private var inflightSyncs: [UUID: Task<Void, Never>] = [:]
    private var lastCooldownAt: [UUID: Date] = [:]
    func isSyncing(accountID: UUID) -> Bool {
        inflightSyncs[accountID] != nil
    }

    /// Runs a cadence-driven pass, skipping it when the Inbox watermark is unchanged, nothing is waiting to be
    /// downloaded or re-stored, and the last full pass is recent.
    func scheduledSync(
        account: MailAccount,
        provider: any MailProviding,
        policy: CacheSyncPolicy,
        store: MailboxCacheStore
    ) async {
        let effectivePolicy = policy.effective(for: account)
        guard effectivePolicy.cacheActive, inflightSyncs[account.id] == nil else { return }

        let (previous, contentPending) = MailboxCacheStore.$currentReadLane.withValue(.background) {
            (store.accountWatermark(accountID: account.id), store.hasPendingContent(accountID: account.id, level: effectivePolicy.scope.level))
        }
        if let lastSynced = previous.lastSyncedAt, Date().timeIntervalSince(lastSynced) < Self.fullPassInterval,
           !contentPending,
           let current = try? await provider.fetchWatermark(),
           let known = previous.watermark, known == current {
            store.saveAccountWatermark(accountID: account.id, watermark: current, checkedAt: Date())
            if store === MailboxCacheStore.shared {
                Task { @MainActor in AppState.shared.cacheRevision &+= 1 }
            }
            return
        }
        await syncNow(account: account, provider: provider, policy: policy, store: store)
    }

    func isInCooldown(accountID: UUID, cooldownSeconds: Int, store: MailboxCacheStore) -> Bool {
        let ttl = TimeInterval(max(cooldownSeconds, 5))
        if let memoryDate = lastCooldownAt[accountID], Date().timeIntervalSince(memoryDate) < ttl {
            return true
        }
        if let persistedDate = store.accountWatermark(accountID: accountID).lastCheckedAt,
           Date().timeIntervalSince(persistedDate) < ttl {
            lastCooldownAt[accountID] = persistedDate
            return true
        }
        return false
    }

    func recordCooldown(accountID: UUID, watermark: String?, synced: Bool = false, store: MailboxCacheStore) {
        let now = Date()
        lastCooldownAt[accountID] = now
        store.saveAccountWatermark(
            accountID: accountID,
            watermark: watermark,
            checkedAt: now,
            syncedAt: synced ? now : nil
        )
    }

    func resetCooldown(accountID: UUID? = nil) {
        if let accountID {
            lastCooldownAt.removeValue(forKey: accountID)
        } else {
            lastCooldownAt.removeAll()
        }
    }

    func cancelSync(accountID: UUID) {
        if let task = inflightSyncs.removeValue(forKey: accountID) {
            task.cancel()
        }
        Task { @MainActor in
            AppState.shared.setAccountSyncing(accountID, isSyncing: false)
            AppState.shared.setAccountSyncIssue(accountID, "Sync paused. Sync Now resumes where it left off.")
        }
    }

    func triggerBackgroundSync(
        account: MailAccount,
        provider: any MailProviding,
        policy: CacheSyncPolicy,
        store: MailboxCacheStore,
        watermark: String? = nil
    ) {
        let effectivePolicy = policy.effective(for: account)
        guard effectivePolicy.cacheActive, provider is any MailMirrorSource else { return }
        if inflightSyncs[account.id] != nil { return }

        let notifyUI = store === MailboxCacheStore.shared
        if notifyUI {
            Task { @MainActor in
                AppState.shared.setAccountSyncing(account.id, isSyncing: true)
            }
        }
        let task = Task.detached(priority: .utility) { [weak self] in
            await MailboxCacheStore.$currentReadLane.withValue(.background) {
                await Self.performSync(
                    account: account,
                    provider: provider,
                    policy: effectivePolicy,
                    store: store,
                    knownWatermark: watermark,
                    notifyUI: notifyUI
                )
            }
            await self?.finishSync(accountID: account.id, notifyUI: notifyUI)
        }
        inflightSyncs[account.id] = task
    }

    func syncNow(
        account: MailAccount,
        provider: any MailProviding,
        policy: CacheSyncPolicy,
        store: MailboxCacheStore
    ) async {
        if let existing = inflightSyncs[account.id] {
            await existing.value
            return
        }
        let effectivePolicy = policy.effective(for: account)
        guard effectivePolicy.cacheActive else { return }
        let notifyUI = store === MailboxCacheStore.shared
        if notifyUI {
            await MainActor.run {
                AppState.shared.setAccountSyncing(account.id, isSyncing: true)
            }
        }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            await MailboxCacheStore.$currentReadLane.withValue(.background) {
                await Self.performSync(
                    account: account,
                    provider: provider,
                    policy: effectivePolicy,
                    store: store,
                    knownWatermark: nil,
                    notifyUI: notifyUI
                )
            }
            await self?.finishSync(accountID: account.id, notifyUI: notifyUI)
        }
        inflightSyncs[account.id] = task
        await task.value
    }

    func waitForInflight(accountID: UUID) async {
        if let task = inflightSyncs[accountID] {
            await task.value
        }
    }

    private func finishSync(accountID: UUID, notifyUI: Bool) {
        inflightSyncs.removeValue(forKey: accountID)
        if notifyUI {
            Task { @MainActor in
                AppState.shared.setAccountSyncing(accountID, isSyncing: false)
            }
        }
    }

    private static let log = Logger(subsystem: "com.mailmcp.app", category: "sync")

    private static func reportProgress(_ accountID: UUID, _ message: String?, fraction: Double? = nil, notifyUI: Bool) {
        guard notifyUI else { return }
        Task { @MainActor in
            AppState.shared.setAccountSyncProgress(accountID, message: message, fraction: fraction)
        }
    }

    /// Why the last pass stopped short (nil after a complete one). Stays on the mailbox's status line after the pass ends.
    private static func reportOutcome(_ account: MailAccount, issue: String?, step: String? = nil, notifyUI: Bool) {
        if let issue {
            log.error("Sync of \(account.id.uuidString, privacy: .public) stopped at \(step ?? "start", privacy: .public): \(issue, privacy: .public)")
        }
        guard notifyUI else { return }
        Task { @MainActor in
            AppState.shared.setAccountSyncIssue(account.id, issue)
        }
    }

    /// One mirror pass (docs/sync-retention.md, v3): every folder's listing, server deletions and flag changes,
    /// content up to the mailbox's sync option, then local re-storing of mail above it and orphan cleanup.
    private static func performSync(
        account: MailAccount,
        provider: any MailProviding,
        policy: CacheSyncPolicy,
        store: MailboxCacheStore,
        knownWatermark: String?,
        notifyUI: Bool
    ) async {
        let capMessage = "Paused at daily safety cap (\(policy.dailyBandwidthCapMB) MB)"
        guard let source = provider as? any MailMirrorSource else {
            reportProgress(account.id, nil, notifyUI: notifyUI)
            return
        }
        if store.dailyBandwidthBytes(accountID: account.id) >= policy.dailyBandwidthCapBytes {
            reportOutcome(account, issue: capMessage, notifyUI: notifyUI)
            return
        }

        let watermark: String?
        if let knownWatermark {
            watermark = knownWatermark
        } else {
            watermark = try? await provider.fetchWatermark()
        }
        log.notice("Sync of \(account.id.uuidString, privacy: .public) started (\(policy.scope.rawValue, privacy: .public))")
        let context = MirrorContext(
            account: account,
            level: policy.scope.level,
            store: store,
            bandwidthCapBytes: policy.dailyBandwidthCapBytes,
            progress: { message, fraction in reportProgress(account.id, message, fraction: fraction, notifyUI: notifyUI) }
        )
        let complete: Bool
        do {
            complete = try await source.mirror(context)
        } catch {
            if !Task.isCancelled {
                reportOutcome(account, issue: "Sync stopped: \(error.localizedDescription)", step: context.lastProgress, notifyUI: notifyUI)
            }
            return
        }
        guard complete, !Task.isCancelled else {
            if context.overBandwidthCap {
                reportOutcome(account, issue: capMessage, step: context.lastProgress, notifyUI: notifyUI)
            } else {
                log.notice("Sync of \(account.id.uuidString, privacy: .public) cancelled at \(context.lastProgress ?? "start", privacy: .public)")
            }
            return
        }
        context.progress("Tidying up…", fraction: 1)
        MailMirror.downgrade(context)
        store.removeOrphanContents(accountID: account.id, keepRemoved: policy.keepRemovedMail)
        store.saveAccountWatermark(accountID: account.id, watermark: watermark, checkedAt: Date(), syncedAt: Date())
        reportProgress(account.id, nil, notifyUI: notifyUI)
        reportOutcome(account, issue: nil, notifyUI: notifyUI)
        log.notice("Sync of \(account.id.uuidString, privacy: .public) complete")
    }
}

final class CachedMailProvider: MailProviding, AttachmentProgressProviding, @unchecked Sendable {
    let account: MailAccount
    let base: any MailProviding
    let policy: CacheSyncPolicy
    let store: MailboxCacheStore
    let coordinator: MailboxSyncCoordinator

    init(
        account: MailAccount,
        base: any MailProviding,
        policy: CacheSyncPolicy = .default,
        store: MailboxCacheStore = .shared,
        coordinator: MailboxSyncCoordinator = .shared
    ) {
        self.account = account
        self.base = base
        self.policy = policy.effective(for: account)
        self.store = store
        self.coordinator = coordinator
    }

    /// Manual-schedule mailboxes only sync when the user presses Sync now.
    private var autoSyncAllowed: Bool {
        policy.cacheActive && account.syncSchedule != .manual
    }

    func testConnection() async throws -> String {
        let ping = try await base.testConnection()
        if autoSyncAllowed {
            await coordinator.triggerBackgroundSync(
                account: account,
                provider: base,
                policy: policy,
                store: store
            )
        }
        return ping
    }

    func fetchWatermark() async throws -> String {
        try await base.fetchWatermark()
    }

    func listFolders() async throws -> [MailFolderCount] {
        try await listFolders(includeCounts: false)
    }

    func listFolders(includeCounts: Bool) async throws -> [MailFolderCount] {
        guard policy.cacheActive else {
            return try await base.listFolders(includeCounts: includeCounts)
        }
        let cached = store.cachedFolders(accountID: account.id)
        let inCooldown = await coordinator.isInCooldown(
            accountID: account.id,
            cooldownSeconds: policy.cooldownSeconds,
            store: store
        )
        if !cached.isEmpty, (!includeCounts || cached.contains(where: { $0.messages != nil })), inCooldown {
            return cached.map {
                MailFolderCount(
                    name: $0.name,
                    messages: includeCounts ? $0.messages : nil,
                    unseen: includeCounts ? $0.unseen : nil,
                    selectable: $0.selectable,
                    remoteID: $0.remoteID
                )
            }
        }
        let fresh = try await base.listFolders(includeCounts: includeCounts)
        store.saveFolders(fresh, accountID: account.id)
        return fresh
    }

    func resolveMailboxes(_ requested: [String]) async throws -> [ResolvedMailbox] {
        guard policy.cacheActive else {
            return try await base.resolveMailboxes(requested)
        }
        let cached = store.cachedFolders(accountID: account.id)
        if !cached.isEmpty {
            let hints = cached.map {
                FolderHint(
                    name: $0.name,
                    remoteID: $0.remoteID,
                    kind: MailboxKind(rawValue: $0.kind)
                )
            }
            let requests = requested.flatMap { MailboxRequest.parse($0) }
            let resolved = MailboxMatcher.resolve(requests, folders: hints)
            if resolved.contains(where: { !$0.name.isEmpty }) {
                return resolved
            }
        }
        let resolved = try await base.resolveMailboxes(requested)
        if let folders = try? await base.listFolders(includeCounts: false), !folders.isEmpty {
            store.saveFolders(folders, accountID: account.id)
        } else {
            let synthesized = resolved
                .filter { !$0.name.isEmpty }
                .map { MailFolderCount(name: $0.name, messages: nil, unseen: nil, selectable: true, remoteID: $0.remoteID) }
            if !synthesized.isEmpty {
                store.saveFolders(synthesized, accountID: account.id)
            }
        }
        return resolved
    }

    func searchFoldered(_ request: FolderSearchSpec) async throws -> [MailSummary] {
        guard policy.cacheActive else {
            return try await base.searchFoldered(request)
        }

        let boxes = request.mailboxes.isEmpty ? ["INBOX"] : request.mailboxes
        let removedBoxes = boxes.filter { $0.caseInsensitiveCompare(MailboxCacheStore.removedFolder) == .orderedSame }
        if !removedBoxes.isEmpty {
            let kept = localSearch(request, boxes: [MailboxCacheStore.removedFolder])
            let serverBoxes = boxes.filter { !removedBoxes.contains($0) }
            guard !serverBoxes.isEmpty else { return kept }
            var serverRequest = request
            serverRequest.mailboxes = serverBoxes
            let listed = try await searchFoldered(serverRequest)
            let merged = (listed + kept).sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            return Array(merged.prefix(max(request.limit, 1)))
        }
        let canServeLocally = store.canSatisfyFromCache(
            accountID: account.id,
            mailboxes: boxes,
            query: request.query,
            after: request.after,
            before: request.before
        )
        let inCooldown = await coordinator.isInCooldown(
            accountID: account.id,
            cooldownSeconds: policy.cooldownSeconds,
            store: store
        )

        // Step 1: within the cooldown and the mirror covers these folders -> local only (no network)
        if inCooldown && canServeLocally {
            return localSearch(request, boxes: boxes)
        }

        // Step 2: cooldown expired -> check the lightweight server watermark before searching
        if canServeLocally {
            let previousWatermark = store.accountWatermark(accountID: account.id).watermark
            if let currentWatermark = try? await base.fetchWatermark() {
                if let previousWatermark, previousWatermark == currentWatermark {
                    await coordinator.recordCooldown(accountID: account.id, watermark: currentWatermark, store: store)
                    return localSearch(request, boxes: boxes)
                }
                // New mail arrived -> answer from the server, write through, and start a mirror pass
                let serverHits = try await base.searchFoldered(request)
                store.saveSummaries(serverHits)
                store.addBandwidthUsage(accountID: account.id, bytes: Int64(serverHits.count) * 600)
                await coordinator.recordCooldown(accountID: account.id, watermark: currentWatermark, store: store)
                if autoSyncAllowed {
                    await coordinator.triggerBackgroundSync(
                        account: account,
                        provider: base,
                        policy: policy,
                        store: store,
                        watermark: currentWatermark
                    )
                }
                return serverHits
            }
        }

        // Step 3: the mirror doesn't cover these folders yet -> server, with write-through
        let serverHits = try await base.searchFoldered(request)
        store.saveSummaries(serverHits)
        store.addBandwidthUsage(accountID: account.id, bytes: Int64(serverHits.count) * 600)
        let watermark = try? await base.fetchWatermark()
        await coordinator.recordCooldown(accountID: account.id, watermark: watermark, store: store)
        if autoSyncAllowed {
            await coordinator.triggerBackgroundSync(
                account: account,
                provider: base,
                policy: policy,
                store: store,
                watermark: watermark
            )
        }
        return serverHits
    }

    private func localSearch(_ request: FolderSearchSpec, boxes: [String]) -> [MailSummary] {
        store.search(
            accountID: account.id,
            mailboxes: boxes,
            query: request.query,
            after: request.after,
            before: request.before,
            limit: request.limit
        )
    }

    func search(query: String, limit: Int) async throws -> [MailSummary] {
        guard policy.cacheActive else {
            return try await base.search(query: query, limit: limit)
        }
        let parsed = MailSearchQuery.parse(query)
        let mailbox = parsed.mailbox ?? "INBOX"
        return try await searchFoldered(
            FolderSearchSpec(
                query: parsed.text,
                mailboxes: [mailbox],
                after: parsed.after,
                before: parsed.before,
                limit: limit
            )
        )
    }

    func messageCount(query: String) async throws -> Int {
        guard policy.cacheActive else {
            return try await base.messageCount(query: query)
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let inCooldown = await coordinator.isInCooldown(
            accountID: account.id,
            cooldownSeconds: policy.cooldownSeconds,
            store: store
        )
        if inCooldown {
            if trimmed.isEmpty, let count = store.messageCount(accountID: account.id, mailbox: "INBOX", unreadOnly: false), count > 0 {
                return count
            }
            if (trimmed == "is:unread" || trimmed == "unseen"),
               let count = store.messageCount(accountID: account.id, mailbox: "INBOX", unreadOnly: true) {
                return count
            }
        }
        return try await base.messageCount(query: query)
    }

    /// From the local `.eml` when it holds the text; otherwise the full source is fetched and kept (opened mail
    /// stays complete whatever the sync option).
    func getMessage(id: String) async throws -> MailMessage {
        guard policy.cacheActive else {
            return try await base.getMessage(id: id)
        }
        if let cached = store.getMessage(accountID: account.id, id: id) {
            return cached
        }
        if MailboxCacheStore.isRemovedID(id) {
            throw MailMCPError.provider("The kept copy of this message is no longer stored")
        }
        if (try? await fetchAndPin(id: id)) != nil, let message = store.getMessage(accountID: account.id, id: id) {
            return message
        }
        let fresh = try await base.getMessage(id: id)
        store.saveMessage(fresh)
        let bytes = Int64(fresh.body.utf8.count + (fresh.bodyHTML?.utf8.count ?? 0) + 1024)
        store.addBandwidthUsage(accountID: account.id, bytes: bytes)
        return fresh
    }

    /// Downloads a listed message's complete source and stores it pinned at Everything.
    @discardableResult
    private func fetchAndPin(id: String) async throws -> Data {
        guard let source = base as? any MailMirrorSource,
              let key = store.contentKey(accountID: account.id, id: id) else {
            throw MailMCPError.provider("Message \(id) is not listed in the cache")
        }
        let raw = try await source.fetchRaw(id: id)
        store.addBandwidthUsage(accountID: account.id, bytes: Int64(raw.count))
        store.saveContent(accountID: account.id, contentKey: key, eml: raw, level: .full, rawSize: raw.count, pinned: true)
        return raw
    }

    func fetchMessagesLightweight(ids: [String]) async throws -> (messages: [MailMessage], bytesDownloaded: Int64) {
        let fetched = try await base.fetchMessagesLightweight(ids: ids)
        if policy.cacheActive && !fetched.messages.isEmpty {
            store.saveMessages(fetched.messages)
            store.addBandwidthUsage(accountID: account.id, bytes: max(fetched.bytesDownloaded, Int64(fetched.messages.count) * 1024))
        }
        return fetched
    }

    func listThreads(query: String?, limit: Int) async throws -> [MailThread] {
        guard policy.cacheActive else {
            return try await base.listThreads(query: query, limit: limit)
        }
        let messages = try await search(query: query ?? "", limit: max(limit * 2, 20))
        if messages.isEmpty {
            return try await base.listThreads(query: query, limit: limit)
        }
        let canonical = store.canonicalThreadIDs(accountID: account.id, keys: Set(messages.compactMap(\.threadID)))
        let linked = messages.map { message -> MailSummary in
            var message = message
            if let key = message.threadID, let thread = canonical[key] { message.threadID = thread }
            return message
        }
        let counts = store.threadMessageCounts(accountID: account.id, threadIDs: Set(linked.compactMap(\.threadID)))
        return Array(MailThread.grouping(linked, account: account, knownCounts: counts).prefix(max(limit, 1)))
    }

    func getThread(id: String, limit: Int) async throws -> [MailMessage] {
        let messages = try await base.getThread(id: id, limit: limit)
        if policy.cacheActive {
            store.saveMessages(messages)
        }
        return messages
    }

    /// From the local `.eml` when it holds the attachment (Everything, or an opened message); otherwise from the server.
    func getAttachment(messageID: String, attachmentID: String) async throws -> MailAttachmentData {
        try await getAttachment(messageID: messageID, attachmentID: attachmentID, expectedSize: nil, onProgress: { _ in })
    }

    func getAttachment(
        messageID: String,
        attachmentID: String,
        expectedSize: Int?,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> MailAttachmentData {
        if let part = try await attachmentBytes(messageID: messageID, attachmentID: attachmentID, onProgress: onProgress) {
            onProgress(1)
            return MailAttachmentData(meta: part.meta, dataBase64: part.data.base64EncodedString())
        }
        if let progressive = base as? any AttachmentProgressProviding {
            return try await progressive.getAttachment(
                messageID: messageID,
                attachmentID: attachmentID,
                expectedSize: expectedSize,
                onProgress: onProgress
            )
        }
        onProgress(nil)
        let data = try await base.getAttachment(messageID: messageID, attachmentID: attachmentID)
        onProgress(1)
        return data
    }

    /// An attachment's decoded bytes from the stored message source, downloading the whole message first when
    /// only part of it is stored. Nil when the provider must serve it instead.
    func attachmentBytes(
        messageID: String,
        attachmentID: String,
        onProgress: (@Sendable (Double?) -> Void)? = nil
    ) async throws -> (meta: MailAttachmentMeta, data: Data)? {
        if MailboxCacheStore.isRemovedID(messageID) {
            let section = attachmentID.hasPrefix("imap:") ? String(attachmentID.dropFirst("imap:".count)) : attachmentID
            guard let part = storedAttachment(messageID: messageID, section: section) else {
                throw MailMCPError.provider("This attachment wasn't stored before the message was removed from the server")
            }
            onProgress?(1)
            return part
        }
        guard policy.cacheActive, attachmentID.hasPrefix("imap:") else { return nil }
        let section = String(attachmentID.dropFirst("imap:".count))
        if let part = storedAttachment(messageID: messageID, section: section) {
            onProgress?(1)
            return part
        }
        // The whole message once, as Apple Mail does: its other attachments are then local too, and the download
        // doesn't queue behind the reader's other server requests the way a single-part fetch does.
        onProgress?(nil)
        if let raw = try? await fetchAndPin(id: messageID) {
            onProgress?(1)
            return MIMEParser.partData(raw: raw, section: section)
        }
        return nil
    }

    private func storedAttachment(messageID: String, section: String) -> (meta: MailAttachmentMeta, data: Data)? {
        guard let stored = store.storedEML(accountID: account.id, id: messageID), stored.level == .full else { return nil }
        return MIMEParser.partData(raw: stored.data, section: section)
    }

    /// Kept copies of removed mail exist only here: read state changes locally, and trash or archive deletes the copy.
    func modify(id: String, action: MailModifyAction, label: String?) async throws {
        if MailboxCacheStore.isRemovedID(id) {
            switch action {
            case .markRead, .markUnread, .star, .unstar:
                store.applyModify(accountID: account.id, id: id, action: action, label: label)
            case .trash, .archive:
                store.deleteRemoved(accountID: account.id, id: id)
            case .addLabel, .removeLabel:
                throw MailMCPError.provider("Labels can't be changed on a message that was removed from the server")
            }
            return
        }
        try await base.modify(id: id, action: action, label: label)
        if policy.cacheActive {
            store.applyModify(accountID: account.id, id: id, action: action, label: label)
            if action == .trash || action == .archive, MessageLocator.parse(id).isIMAP {
                await syncAfterMove()
            }
        }
    }

    func createDraft(to: [String], cc: [String], bcc: [String], subject: String, body: String) async throws -> String {
        try await base.createDraft(to: to, cc: cc, bcc: bcc, subject: subject, body: body)
    }

    func send(to: [String], cc: [String], bcc: [String], subject: String, body: String, extraHeaders: [String: String]) async throws -> String {
        try await base.send(to: to, cc: cc, bcc: bcc, subject: subject, body: body, extraHeaders: extraHeaders)
    }

    func listDrafts(limit: Int) async throws -> [MailDraft] {
        try await base.listDrafts(limit: limit)
    }

    func updateDraft(id: String, to: [String], cc: [String], bcc: [String], subject: String, body: String) async throws -> String {
        try await base.updateDraft(id: id, to: to, cc: cc, bcc: bcc, subject: subject, body: body)
    }

    func deleteDraft(id: String) async throws {
        try await base.deleteDraft(id: id)
        if policy.cacheActive {
            store.deleteMessage(accountID: account.id, id: id)
        }
    }

    func fileMessage(id: String, folder: String?, addLabels: [String], removeLabels: [String]) async throws {
        if MailboxCacheStore.isRemovedID(id) {
            throw MailMCPError.provider("A message removed from the server can't be filed back into a server folder")
        }
        try await base.fileMessage(id: id, folder: folder, addLabels: addLabels, removeLabels: removeLabels)
        if policy.cacheActive {
            store.applyFileMessage(accountID: account.id, id: id, folder: folder, addLabels: addLabels, removeLabels: removeLabels)
            if let folder, !folder.isEmpty, MessageLocator.parse(id).isIMAP {
                await syncAfterMove()
            }
        }
    }

    func fileMatching(query: String, folder: String, mailbox: String?, limit: Int?) async throws -> Int {
        let count = try await base.fileMatching(query: query, folder: folder, mailbox: mailbox, limit: limit)
        if policy.cacheActive, count > 0 {
            await syncAfterMove()
        }
        return count
    }

    /// Moved IMAP mail gets new UIDs in its destination; a pass lists it there under ids that open it.
    private func syncAfterMove() async {
        await coordinator.resetCooldown(accountID: account.id)
        store.invalidateLazyQueries(accountID: account.id)
        if autoSyncAllowed {
            await coordinator.triggerBackgroundSync(
                account: account,
                provider: base,
                policy: policy,
                store: store
            )
        }
    }

    func frequentContacts(limit: Int) async throws -> [MailContact] {
        if policy.cacheActive {
            let cached = store.frequentContacts(accountID: account.id, accountEmail: account.email, limit: limit)
            if !cached.isEmpty {
                return cached
            }
        }
        return try await base.frequentContacts(limit: limit)
    }
}
