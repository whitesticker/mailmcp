import Foundation
import OSLog

/// Keeps a local copy of a whole account at one stored level: every folder's listing, each message's `.eml`,
/// and the server's deletions, moves and flag changes.
protocol MailMirrorSource: Sendable {
    /// One pass: list every folder, add and remove rows, refresh flags, then bring stored messages up to
    /// `context.level`. Returns false when the pass stopped early (cancelled or at the bandwidth cap).
    func mirror(_ context: MirrorContext) async throws -> Bool
    /// The message exactly as the server holds it, for opening it or extracting an attachment.
    func fetchRaw(id: String) async throws -> Data
}

/// What a mirror pass needs besides the server: where to store, how far to go, and when to stop.
final class MirrorContext: @unchecked Sendable {
    let account: MailAccount
    let level: EMLLevel
    let store: MailboxCacheStore
    let bandwidthCapBytes: Int64
    private let progressHandler: @Sendable (String?, Double?) -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var lastMessage: String?

    init(
        account: MailAccount,
        level: EMLLevel,
        store: MailboxCacheStore,
        bandwidthCapBytes: Int64,
        progress: @escaping @Sendable (String?, Double?) -> Void = { _, _ in }
    ) {
        self.account = account
        self.level = level
        self.store = store
        self.bandwidthCapBytes = bandwidthCapBytes
        self.progressHandler = progress
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var overBandwidthCap: Bool {
        store.dailyBandwidthBytes(accountID: account.id) >= bandwidthCapBytes
    }

    /// True when the pass should stop before its next batch.
    var shouldStop: Bool { isCancelled || overBandwidthCap }

    func countBytes(_ bytes: Int) {
        store.addBandwidthUsage(accountID: account.id, bytes: Int64(bytes))
    }

    /// `fraction` is the share of the pass done (0...1), or nil when it can't be told.
    func progress(_ message: String?, fraction: Double? = nil) {
        lock.lock()
        lastMessage = message
        lock.unlock()
        progressHandler(message, fraction.map { min(max($0, 0), 1) })
    }

    /// The step the pass was on, for reporting where it stopped.
    var lastProgress: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastMessage
    }
}

enum MailMirror {
    static let log = Logger(subsystem: "com.mailmcp.app", category: "sync")

    private static let blockingQueue = DispatchQueue(
        label: "mailmcp.mirror.blocking",
        qos: .utility,
        attributes: .concurrent
    )

    /// Runs blocking socket/file work on a dedicated GCD queue off Swift's cooperative pool;
    /// cancelling the caller marks `context` cancelled so the next batch stops cleanly.
    static func runBlocking<T: Sendable>(_ context: MirrorContext?, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        if Task.isCancelled {
            context?.cancel()
            throw CancellationError()
        }
        let lane = MailboxCacheStore.currentReadLane
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                blockingQueue.async {
                    if context?.isCancelled == true {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let result: Result<T, Error> = MailboxCacheStore.$currentReadLane.withValue(lane) {
                        Result { try work() }
                    }
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            context?.cancel()
        }
    }

    /// A listing row and its envelope, built from a message's header block.
    static func row(
        account: MailAccount,
        id: String,
        mailbox: String?,
        uid: UInt32?,
        header: Data,
        flags: [String],
        isUnread: Bool,
        snippet: String = "",
        fallbackDate: Date? = nil,
        threadID: String? = nil
    ) -> MirrorRow {
        let envelope = EML.envelope(of: header)
        let summary = MailSummary(
            id: id,
            accountID: account.id,
            accountEmail: account.email,
            threadID: threadID ?? envelope.threadKey,
            from: envelope.from,
            to: envelope.to,
            subject: envelope.subject.isEmpty ? "(no subject)" : envelope.subject,
            date: envelope.date ?? fallbackDate,
            snippet: snippet,
            isUnread: isUnread,
            labels: flags,
            mailbox: mailbox,
            mailboxKind: mailbox.map { MailboxMatcher.kind(ofName: $0).rawValue },
            rfcMessageID: envelope.messageID
        )
        return MirrorRow(
            summary: summary,
            cc: envelope.cc,
            bcc: envelope.bcc,
            contentKey: MailboxCacheStore.contentKey(rfcMessageID: envelope.messageID, fallback: id),
            uid: uid
        )
    }

    /// Saves header-level content for rows whose message isn't stored yet (never lowers a stored level).
    static func saveHeaderContent(_ items: [(key: String, header: Data, rawSize: Int?)], context: MirrorContext) {
        for item in items where context.store.storedLevel(accountID: context.account.id, contentKey: item.key) == nil {
            context.store.saveContent(
                accountID: context.account.id,
                contentKey: item.key,
                eml: EML.headersOnly(item.header),
                level: .headers,
                rawSize: item.rawSize
            )
        }
    }

    /// Re-stores unopened messages above the account's level at that level, locally.
    static func downgrade(_ context: MirrorContext) {
        let store = context.store
        let accountID = context.account.id
        var attempted = Set<String>()
        while !context.isCancelled && !Task.isCancelled {
            let batch = store.contentsAbove(accountID: accountID, level: context.level, limit: 50, excluding: attempted)
            guard !batch.isEmpty else { return }
            attempted.formUnion(batch.map(\.contentKey))
            var updates: [MailboxCacheStore.DowngradedContentItem] = []
            updates.reserveCapacity(batch.count)
            for item in batch {
                if context.isCancelled || Task.isCancelled { break }
                autoreleasepool {
                    let targetLevel: EMLLevel
                    let payload: Data
                    if let data = store.emlStore.read(item.path) {
                        targetLevel = context.level
                        payload = EML.downgrade(data, to: context.level)
                    } else {
                        targetLevel = .headers
                        payload = Data("\r\n".utf8)
                    }
                    if let written = try? store.emlStore.write(payload, accountID: accountID, contentKey: item.contentKey) {
                        updates.append(MailboxCacheStore.DowngradedContentItem(
                            contentKey: item.contentKey,
                            emlPath: written.path,
                            emlBytes: written.bytes,
                            previousPath: item.path,
                            level: targetLevel
                        ))
                    }
                }
            }
            if !updates.isEmpty {
                store.applyDowngrades(accountID: accountID, items: updates)
            }
        }
    }

    /// Content passes for providers that only hand out whole messages (Gmail API, Graph): fetch the source, then
    /// store it at the account's level. Returns false when it stopped early.
    static func upgradeByRaw(_ context: MirrorContext, source: any MailMirrorSource) async throws -> Bool {
        let store = context.store
        let accountID = context.account.id
        var attempted = Set<String>()
        var stored = 0
        let noun = context.level == .full ? "messages" : "message text"
        let total = max(store.pendingContentCount(accountID: accountID, below: context.level), 1)
        while true {
            if context.shouldStop { return false }
            let candidates = store.contentCandidates(accountID: accountID, below: context.level, excluding: attempted, limit: 25)
            guard !candidates.isEmpty else { return true }
            attempted.formUnion(candidates.map(\.contentKey))
            context.progress("Downloading \(noun) (\(stored.formatted()) of \(total.formatted()))…", fraction: Double(attempted.count - candidates.count) / Double(total))
            for candidate in candidates {
                if context.shouldStop || Task.isCancelled { return false }
                guard let raw = try? await source.fetchRaw(id: candidate.messageID) else { continue }
                context.countBytes(raw.count)
                let eml = context.level == .full ? raw : EML.downgrade(raw, to: .text)
                let attachments = context.level == .full ? nil : MIMEParser.parse(raw: raw).attachments
                if store.saveContent(accountID: accountID, contentKey: candidate.contentKey, eml: eml, level: context.level, rawSize: raw.count, attachments: attachments) {
                    stored += 1
                }
            }
        }
    }

    static func uidSet(_ uids: [UInt32]) -> String {
        uids.map(String.init).joined(separator: ",")
    }
}

/// IMAP mailbox names travel in modified UTF-7 (RFC 3501 §5.1.3); the app stores and shows them decoded.
enum IMAPMailboxName {
    static func decode(_ wire: String) -> String {
        guard wire.contains("&") else { return wire }
        var result = ""
        var index = wire.startIndex
        while index < wire.endIndex {
            let character = wire[index]
            guard character == "&", let end = wire[index...].firstIndex(of: "-") else {
                result.append(character)
                index = wire.index(after: index)
                continue
            }
            let encoded = wire[wire.index(after: index)..<end]
            if encoded.isEmpty {
                result.append("&")
            } else {
                var base64 = encoded.replacingOccurrences(of: ",", with: "/")
                while base64.count % 4 != 0 { base64.append("=") }
                if let data = Data(base64Encoded: base64), let text = String(data: data, encoding: .utf16BigEndian) {
                    result.append(text)
                } else {
                    result.append(contentsOf: wire[index...end])
                }
            }
            index = wire.index(after: end)
        }
        return result
    }

    static func encode(_ name: String) -> String {
        var result = ""
        var pending = ""
        func flush() {
            guard !pending.isEmpty else { return }
            let data = pending.data(using: .utf16BigEndian) ?? Data()
            let base64 = data.base64EncodedString()
                .replacingOccurrences(of: "/", with: ",")
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))
            result += "&\(base64)-"
            pending = ""
        }
        for scalar in name.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value <= 0x7E {
                flush()
                result += scalar == "&" ? "&-" : String(scalar)
            } else {
                pending.unicodeScalars.append(scalar)
            }
        }
        flush()
        return result
    }
}

struct IMAPMirrorSource: MailMirrorSource {
    let account: MailAccount
    let settings: IMAPSettings

    private static let listBatch = 250
    /// Gmail can stay silent for well over 30 seconds while it gathers a large folder's UIDs or flags.
    private static let responseTimeout: TimeInterval = 120
    private static let textBatch = 25
    private static let fullBatchBytes = 12 * 1024 * 1024

    func mirror(_ context: MirrorContext) async throws -> Bool {
        let source = self
        return try await MailMirror.runBlocking(context) { try source.mirrorBlocking(context) }
    }

    func fetchRaw(id: String) async throws -> Data {
        let locator = MessageLocator.parse(id)
        guard case .imap(let folder, let uidText) = locator, let uid = locator.allMailUID ?? UInt32(uidText) else {
            throw MailMCPError.provider("Not an IMAP message id: \(id)")
        }
        let throughAllMail = locator.allMailUID != nil
        let settings = self.settings
        return try await MailMirror.runBlocking(nil) {
            let client = IMAPClient(settings: settings)
            try client.connect()
            defer { client.disconnect() }
            if throughAllMail {
                guard let allMail = try client.listFolders().first(where: { $0.flags.contains { $0.caseInsensitiveCompare("\\All") == .orderedSame } }) else {
                    throw MailMCPError.provider("This account has no All Mail folder.")
                }
                _ = try client.selectInfo(allMail.name, condStore: false)
            } else {
                _ = try client.selectInfo(IMAPMailboxName.encode(folder), condStore: false)
            }
            let records = try client.uidFetchRecords(String(uid), items: "UID BODY.PEEK[]")
            guard let raw = records.first(where: { $0.uid == uid })?.sections[""] else {
                throw MailMCPError.provider("The message is no longer in \(folder).")
            }
            return raw
        }
    }

    // MARK: - Pass

    private struct Folder {
        var wire: String
        var name: String
        var flags: [String]

        func hasFlag(_ flag: String) -> Bool {
            flags.contains { $0.caseInsensitiveCompare(flag) == .orderedSame }
        }
    }

    private func connectedClient() throws -> IMAPClient {
        let client = IMAPClient(settings: settings, responseTimeout: Self.responseTimeout)
        try client.connect()
        return client
    }

    /// Runs `step`; after a dropped or stalled connection, reconnects and runs it once more.
    private func withReconnect<T>(_ client: inout IMAPClient, _ what: String, _ step: (IMAPClient) throws -> T) throws -> T {
        do {
            return try step(client)
        } catch MailMCPError.network(let reason) {
            MailMirror.log.notice("Reconnecting to \(account.id.uuidString, privacy: .public) after \(reason, privacy: .public) at \(what, privacy: .public)")
            client.disconnect()
            client = try connectedClient()
            return try step(client)
        }
    }

    private func mirrorBlocking(_ context: MirrorContext) throws -> Bool {
        var client = try connectedClient()
        defer { client.disconnect() }
        let caps = (try? client.capabilities()) ?? []
        let condStore = caps.contains("CONDSTORE") || caps.contains("QRESYNC")
        let gmail = caps.contains("X-GM-EXT-1")

        context.progress("Checking folders…")
        let folders = try client.listFolders().map {
            Folder(wire: $0.name, name: IMAPMailboxName.decode($0.name), flags: $0.flags)
        }
        context.store.saveFolders(
            folders.map { MailFolderCount(name: $0.name, messages: nil, unseen: nil, selectable: !$0.hasFlag("\\Noselect") && !$0.hasFlag("\\NonExistent")) },
            accountID: account.id
        )
        let wireNames = Dictionary(folders.map { ($0.name, $0.wire) }, uniquingKeysWith: { first, _ in first })
        let allMail = gmail ? folders.first { $0.hasFlag("\\All") } : nil

        let mirrored = Self.mirroredFolders(folders)
        for (index, folder) in mirrored.enumerated() {
            if context.shouldStop { return false }
            let slot = (done: Double(index), count: Double(mirrored.count))
            let complete = try withReconnect(&client, folder.name) { client in
                try mirrorFolder(folder, client: client, condStore: condStore, allMail: allMail, context: context) { share in
                    (slot.done + share) / slot.count * Self.listingShare(context)
                }
            }
            if !complete { return false }
        }

        if context.level > .headers {
            let complete = try withReconnect(&client, "downloading") { client in
                try upgradeContent(client: client, wireNames: wireNames, allMail: allMail, context: context)
            }
            if !complete { return false }
        }
        return true
    }

    /// Every selectable folder but Drafts (and Gmail's Important, which only repeats All Mail), Inbox first.
    private static func mirroredFolders(_ folders: [Folder]) -> [Folder] {
        let selectable = folders.filter { folder in
            !folder.hasFlag("\\Noselect") && !folder.hasFlag("\\NonExistent") && !folder.hasFlag("\\Drafts")
                && !folder.hasFlag("\\Important")
                && MailboxMatcher.kind(ofName: folder.name) != .drafts
        }
        func rank(_ folder: Folder) -> Int {
            if folder.name.caseInsensitiveCompare("INBOX") == .orderedSame { return 0 }
            if folder.hasFlag("\\Sent") || MailboxMatcher.kind(ofName: folder.name) == .sent { return 1 }
            if folder.hasFlag("\\All") || MailboxMatcher.kind(ofName: folder.name) == .all { return 2 }
            if folder.hasFlag("\\Junk") || folder.hasFlag("\\Trash") { return 4 }
            return 3
        }
        return selectable.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    /// The part of the progress bar listing takes; downloading content takes the rest.
    private static func listingShare(_ context: MirrorContext) -> Double {
        context.level > .headers ? 0.3 : 1
    }

    /// Lists one folder into the cache. Returns false when it stopped before the end. `overall` maps the share of
    /// this folder done to the share of the pass done.
    private func mirrorFolder(
        _ folder: Folder,
        client: IMAPClient,
        condStore: Bool,
        allMail: Folder?,
        context: MirrorContext,
        overall: (Double) -> Double
    ) throws -> Bool {
        let store = context.store
        context.progress("Checking \(folder.name)…", fraction: overall(0))
        guard let info = try client.selectInfoIfOpenable(folder.wire, condStore: condStore) else {
            if let allMail, allMail.wire != folder.wire {
                return try mirrorLabelThroughAllMail(folder, allMail: allMail, client: client, context: context, overall: overall)
            }
            MailMirror.log.notice("Skipped \(folder.name, privacy: .public) for \(account.id.uuidString, privacy: .public): the server listed it but won’t open it")
            return true
        }
        let state = store.folderMirrorState(accountID: account.id, folder: folder.name)
        if let known = state.uidValidity, known != info.uidValidity {
            store.deleteFolderRows(accountID: account.id, folder: folder.name)
        } else if store.folderRowCount(accountID: account.id, folder: folder.name, idContaining: Self.allMailIDFragment, matching: true) > 0 {
            // Listed through All Mail before; those UIDs mean nothing in the folder itself.
            store.deleteFolderRows(accountID: account.id, folder: folder.name)
        }
        let local = store.folderUIDs(accountID: account.id, folder: folder.name)
        let remote = info.exists > 0 ? try client.uidSearchAll() : []
        let remoteSet = Set(remote)
        context.countBytes(remote.count * 6)

        store.deleteRows(accountID: account.id, folder: folder.name, uids: local.keys.filter { !remoteSet.contains($0) })

        // Flags of mail already listed: only what changed since the last pass when the server supports CONDSTORE.
        let existing = Set(local.keys).intersection(remoteSet)
        if !existing.isEmpty {
            var records: [IMAPFetchRecord]?
            if condStore, let known = state.highestModSeq, state.uidValidity == info.uidValidity, let current = info.highestModSeq {
                records = current == known ? [] : try client.uidFetchRecords("1:*", items: "UID FLAGS", changedSince: known)
            } else {
                records = try client.uidFetchRecords("1:*", items: "UID FLAGS")
            }
            let changes = (records ?? []).filter { existing.contains($0.uid) }.map { (uid: $0.uid, flags: $0.flags) }
            context.countBytes(changes.count * 60)
            store.updateFlags(accountID: account.id, folder: folder.name, changes)
        }

        let fresh = remote.filter { local[$0] == nil }.sorted(by: >)
        var listed = 0
        for start in stride(from: 0, to: fresh.count, by: Self.listBatch) {
            if context.shouldStop { return false }
            let batch = Array(fresh[start..<min(start + Self.listBatch, fresh.count)])
            context.progress(
                fresh.count > Self.listBatch
                    ? "Listing \(folder.name) (\(listed.formatted()) of \(fresh.count.formatted()))…"
                    : "Listing \(folder.name)…",
                fraction: overall(Double(listed) / Double(fresh.count))
            )
            try listBatch(batch, folder: folder, client: client, context: context)
            listed += batch.count
        }

        store.saveFolderMirrorState(accountID: account.id, folder: folder.name, uidValidity: info.uidValidity, highestModSeq: info.highestModSeq)
        store.updateFolderSyncState(
            accountID: account.id,
            folderName: folder.name,
            watermark: nil,
            syncedCount: remote.count,
            oldestSyncedAt: nil,
            isFullySynced: true
        )
        store.saveFolders([MailFolderCount(name: folder.name, messages: remote.count, unseen: nil, selectable: true)], accountID: account.id)
        return true
    }

    private static let allMailIDFragment = "|" + MessageLocator.allMailUIDPrefix

    /// A Gmail label the server lists but won't open: its messages are found in All Mail by label and listed
    /// under the label with All Mail's UIDs (marked in their ids). Skipped when Gmail can't match the label either.
    private func mirrorLabelThroughAllMail(
        _ folder: Folder,
        allMail: Folder,
        client: IMAPClient,
        context: MirrorContext,
        overall: (Double) -> Double
    ) throws -> Bool {
        let store = context.store
        let info = try client.selectInfo(allMail.wire, condStore: false)
        guard let remote = try labelUIDs(folder, client: client) else {
            MailMirror.log.notice("Skipped \(folder.name, privacy: .public) for \(account.id.uuidString, privacy: .public): Gmail won’t open the label or find mail by it")
            return true
        }
        let remoteSet = Set(remote)
        context.countBytes(remote.count * 6)

        let state = store.folderMirrorState(accountID: account.id, folder: folder.name)
        if state.uidValidity != info.uidValidity
            || store.folderRowCount(accountID: account.id, folder: folder.name, idContaining: Self.allMailIDFragment, matching: false) > 0 {
            store.deleteFolderRows(accountID: account.id, folder: folder.name)
        }
        let local = store.folderUIDs(accountID: account.id, folder: folder.name)
        store.deleteRows(accountID: account.id, folder: folder.name, uids: local.keys.filter { !remoteSet.contains($0) })

        let existing = Array(Set(local.keys).intersection(remoteSet)).sorted()
        for start in stride(from: 0, to: existing.count, by: Self.listBatch) {
            let batch = Array(existing[start..<min(start + Self.listBatch, existing.count)])
            let records = try client.uidFetchRecords(MailMirror.uidSet(batch), items: "UID FLAGS")
            context.countBytes(records.count * 60)
            store.updateFlags(accountID: account.id, folder: folder.name, records.map { (uid: $0.uid, flags: $0.flags) })
        }

        let fresh = remote.filter { local[$0] == nil }.sorted(by: >)
        var listed = 0
        for start in stride(from: 0, to: fresh.count, by: Self.listBatch) {
            if context.shouldStop { return false }
            let batch = Array(fresh[start..<min(start + Self.listBatch, fresh.count)])
            context.progress("Listing \(folder.name)…", fraction: overall(Double(listed) / Double(fresh.count)))
            try listBatch(batch, folder: folder, client: client, context: context) { MessageLocator.allMailUIDPrefix + String($0) }
            listed += batch.count
        }

        store.saveFolderMirrorState(accountID: account.id, folder: folder.name, uidValidity: info.uidValidity, highestModSeq: nil)
        store.updateFolderSyncState(
            accountID: account.id,
            folderName: folder.name,
            watermark: nil,
            syncedCount: remote.count,
            oldestSyncedAt: nil,
            isFullySynced: true
        )
        store.saveFolders([MailFolderCount(name: folder.name, messages: remote.count, unseen: nil, selectable: true)], accountID: account.id)
        MailMirror.log.notice("Listed \(folder.name, privacy: .public) for \(account.id.uuidString, privacy: .public) through All Mail (\(remote.count) messages)")
        return true
    }

    /// All Mail UIDs carrying `folder`'s label, trying the spellings Gmail may know it by. Nil when none is accepted;
    /// an empty answer counts only when no other spelling finds anything.
    private func labelUIDs(_ folder: Folder, client: IMAPClient) throws -> [UInt32]? {
        let plain = folder.name.replacingOccurrences(of: "\u{00A0}", with: " ")
        var criteria = ["X-GM-LABELS \(IMAPClient.quote(folder.wire))"]
        if plain != folder.name {
            criteria.append("X-GM-LABELS \(IMAPClient.quote(IMAPMailboxName.encode(plain)))")
        }
        if plain.allSatisfy(\.isASCII) {
            criteria.append("X-GM-RAW \(IMAPClient.quote("label:\"\(plain)\""))")
        }
        var accepted: [UInt32]?
        for criterion in criteria {
            guard let uids = try client.uidSearchIfAccepted(criterion) else { continue }
            if !uids.isEmpty { return uids }
            accepted = accepted ?? uids
        }
        return accepted
    }

    /// New UIDs: Message-IDs first, so copies already listed in another folder reuse their envelope and `.eml`;
    /// full header blocks only for messages seen for the first time.
    private func listBatch(
        _ uids: [UInt32],
        folder: Folder,
        client: IMAPClient,
        context: MirrorContext,
        uidText: (UInt32) -> String = { String($0) }
    ) throws {
        let records = try client.uidFetchRecords(
            MailMirror.uidSet(uids),
            items: "UID FLAGS RFC822.SIZE INTERNALDATE BODY.PEEK[HEADER.FIELDS (MESSAGE-ID)]"
        )
        context.countBytes(records.count * 160)
        var byUID: [UInt32: IMAPFetchRecord] = [:]
        var memberships: [MirrorMembership] = []
        for record in records where record.uid != 0 {
            byUID[record.uid] = record
            let idHeader = record.sections.first { $0.key.hasPrefix("HEADER.FIELDS") }?.value ?? Data()
            let messageID = EML.envelope(of: idHeader).messageID
            let id = MessageLocator.imap(folder: folder.name, uid: uidText(record.uid)).wire
            memberships.append(MirrorMembership(
                id: id,
                mailbox: folder.name,
                uid: record.uid,
                contentKey: MailboxCacheStore.contentKey(rfcMessageID: messageID, fallback: id),
                flags: record.flags,
                isUnread: !record.flags.contains { $0.caseInsensitiveCompare("\\Seen") == .orderedSame }
            ))
        }
        let missing = context.store.saveMemberships(accountID: account.id, accountEmail: account.email, memberships)
        guard !missing.isEmpty else { return }

        let headers = try client.uidFetchRecords(MailMirror.uidSet(missing.compactMap(\.uid)), items: "UID BODY.PEEK[HEADER]")
        var rows: [MirrorRow] = []
        var contents: [(key: String, header: Data, rawSize: Int?)] = []
        for record in headers {
            guard let header = record.sections["HEADER"], let item = missing.first(where: { $0.uid == record.uid }) else { continue }
            context.countBytes(header.count)
            let listing = byUID[record.uid]
            let row = MailMirror.row(
                account: account,
                id: item.id,
                mailbox: folder.name,
                uid: record.uid,
                header: header,
                flags: item.flags,
                isUnread: item.isUnread,
                fallbackDate: RFC822.date(from: listing?.internalDate)
            )
            rows.append(row)
            contents.append((row.contentKey, header, listing?.size))
        }
        MailMirror.saveHeaderContent(contents, context: context)
        context.store.saveMirrorRows(rows)
    }

    // MARK: - Content

    /// Brings stored messages up to the account's level, newest first. Returns false when it stopped early.
    private func upgradeContent(client: IMAPClient, wireNames: [String: String], allMail: Folder?, context: MirrorContext) throws -> Bool {
        var attempted = Set<String>()
        var stored = 0
        let noun = context.level == .full ? "messages" : "message text"
        let total = max(context.store.pendingContentCount(accountID: account.id, below: context.level), 1)
        while true {
            if context.shouldStop { return false }
            let candidates = context.store.contentCandidates(accountID: account.id, below: context.level, excluding: attempted, limit: 100)
                .filter { $0.mailbox != nil && $0.uid != nil }
            guard !candidates.isEmpty else { return true }
            let done = Double(attempted.count) / Double(total)
            attempted.formUnion(candidates.map(\.contentKey))
            context.progress(
                "Downloading \(noun) (\(stored.formatted()) of \(total.formatted()))…",
                fraction: Self.listingShare(context) + (1 - Self.listingShare(context)) * done
            )

            // Rows listed through All Mail are fetched there, by the UID their id carries.
            let byFolder = Dictionary(grouping: candidates) { candidate -> String in
                if let allMail, MessageLocator.parse(candidate.messageID).allMailUID != nil { return allMail.wire }
                return wireNames[candidate.mailbox ?? ""] ?? IMAPMailboxName.encode(candidate.mailbox ?? "")
            }
            for (wire, items) in byFolder {
                if context.shouldStop { return false }
                guard try client.selectInfoIfOpenable(wire, condStore: false) != nil else {
                    continue
                }
                if context.level == .full {
                    stored += try fetchFull(items, client: client, context: context)
                } else {
                    stored += try fetchText(items, client: client, context: context)
                }
            }
        }
    }

    private func fetchFull(_ items: [ContentCandidate], client: IMAPClient, context: MirrorContext) throws -> Int {
        var stored = 0
        var batch: [ContentCandidate] = []
        var batchBytes = 0
        func flush() throws {
            guard !batch.isEmpty else { return }
            let keys = Dictionary(batch.map { ($0.uid ?? 0, $0.contentKey) }, uniquingKeysWith: { first, _ in first })
            for record in try client.uidFetchRecords(MailMirror.uidSet(batch.compactMap(\.uid)), items: "UID BODY.PEEK[]") {
                guard let raw = record.sections[""], let key = keys[record.uid] else { continue }
                context.countBytes(raw.count)
                if context.store.saveContent(accountID: account.id, contentKey: key, eml: raw, level: .full, rawSize: raw.count) {
                    stored += 1
                }
            }
            batch = []
            batchBytes = 0
        }
        for item in items {
            if context.shouldStop { break }
            batch.append(item)
            batchBytes += item.rawSize ?? 200_000
            if batchBytes >= Self.fullBatchBytes || batch.count >= Self.textBatch { try flush() }
        }
        if !context.shouldStop { try flush() }
        return stored
    }

    private func fetchText(_ items: [ContentCandidate], client: IMAPClient, context: MirrorContext) throws -> Int {
        let uids = items.compactMap(\.uid)
        let keys = Dictionary(items.map { ($0.uid ?? 0, $0.contentKey) }, uniquingKeysWith: { first, _ in first })
        var plans: [UInt32: (text: [IMAPBodyPart], attachments: [MailAttachmentMeta], size: Int?)] = [:]
        for start in stride(from: 0, to: uids.count, by: 50) {
            let chunk = Array(uids[start..<min(start + 50, uids.count)])
            for record in try client.uidFetchRecords(MailMirror.uidSet(chunk), items: "UID RFC822.SIZE BODYSTRUCTURE") {
                guard let structure = record.bodyStructure else { continue }
                let leaves = IMAPBodyPart.leaves(of: structure)
                var textParts: [IMAPBodyPart] = []
                for kind in ["plain", "html"] {
                    if let part = leaves.first(where: { !$0.isAttachment && $0.type == "text" && $0.subtype == kind }) {
                        textParts.append(part)
                    }
                }
                let attachments = leaves.filter(\.isAttachment).map {
                    MailAttachmentMeta(id: "imap:\($0.section)", filename: $0.filename ?? "attachment-\($0.section)", mimeType: $0.mimeType, size: $0.decodedSize)
                }
                plans[record.uid] = (textParts, attachments, record.size)
            }
            context.countBytes(chunk.count * 400)
        }

        // Messages with the same text sections share one FETCH.
        let groups = Dictionary(grouping: plans.keys) { uid in plans[uid]?.text.map(\.section).joined(separator: " ") ?? "" }
        var stored = 0
        for (sectionList, groupUIDs) in groups {
            let sections = sectionList.split(separator: " ").map(String.init)
            let items = (["UID", "BODY.PEEK[HEADER]"] + sections.map { "BODY.PEEK[\($0)]" }).joined(separator: " ")
            for start in stride(from: 0, to: groupUIDs.count, by: Self.textBatch) {
                if context.shouldStop { return stored }
                let chunk = Array(groupUIDs[start..<min(start + Self.textBatch, groupUIDs.count)])
                for record in try client.uidFetchRecords(MailMirror.uidSet(chunk), items: items) {
                    guard let plan = plans[record.uid], let key = keys[record.uid], let header = record.sections["HEADER"] else { continue }
                    var text = ""
                    var html: String?
                    var bytes = header.count
                    for part in plan.text {
                        guard let data = record.sections[part.section] else { continue }
                        bytes += data.count
                        let decoded = MIMEParser.decodePart(data, encoding: part.encoding, charset: part.parameters["charset"])
                        if part.subtype == "html" { html = decoded } else { text = decoded }
                    }
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let html {
                        text = MailText.plainText(fromHTML: html)
                    }
                    context.countBytes(bytes)
                    let eml = EML.textOnly(headerBlock: EML.headerBlock(of: header), text: text, html: html, omitted: plan.attachments)
                    if context.store.saveContent(
                        accountID: account.id, contentKey: key, eml: eml, level: .text,
                        rawSize: plan.size, attachments: plan.attachments
                    ) {
                        stored += 1
                    }
                }
            }
        }
        return stored
    }
}
