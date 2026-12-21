import CryptoKit
import Darwin
import Foundation
import SQLite3

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

extension Notification.Name {
    static let mailboxCacheDidChange = Notification.Name("MailMCP.mailboxCacheDidChange")
}

struct CachedFolderRecord: Codable, Hashable, Sendable {
    var accountID: UUID
    var name: String
    var remoteID: String?
    var kind: String
    var selectable: Bool
    var messages: Int?
    var unseen: Int?
    var watermark: String?
    var syncedCount: Int
    var oldestSyncedAt: Date?
    var isFullySynced: Bool
    var lastSyncedAt: Date?
}

struct AccountCacheStats: Sendable, Equatable {
    var accountID: UUID
    /// Listing rows (one per folder copy).
    var envelopeCount: Int = 0
    /// Distinct messages stored as `.eml`, and how many of them hold text or everything.
    var contentCount: Int = 0
    var bodyCount: Int = 0
    var fullCount: Int = 0
    var folderCount: Int = 0
    var attachmentCount: Int = 0
    var attachmentBytes: Int64 = 0
    var storedAttachmentBytes: Int64 = 0
    var emlBytes: Int64 = 0
    var indexBytes: Int64 = 0
    var oldestMessageAt: Date?
    var newestMessageAt: Date?
    var lastSyncedAt: Date?
    var lastCheckedAt: Date?
    var watermark: String?
    var dailyBandwidthBytes: Int64 = 0
    /// Kept copies of mail removed from the server (included in the counts and bytes above).
    var removedCount: Int = 0
    var removedBytes: Int64 = 0

    var storageBytes: Int64 { emlBytes + indexBytes }
}

struct MailboxCacheStats: Sendable {
    var messageCount: Int = 0
    var contentCount: Int = 0
    var bodyCount: Int = 0
    var folderCount: Int = 0
    var attachmentCount: Int = 0
    var emlBytes: Int64 = 0
    /// Kept copies of mail removed from the server (included in the counts and bytes above).
    var removedCount: Int = 0
    var removedBytes: Int64 = 0
    /// Attachment bytes inside stored files, not counting kept copies of removed mail.
    var storedAttachmentBytes: Int64 = 0
    var indexBytes: Int64 = 0
    var sizeBytes: Int64 { emlBytes + indexBytes }
    var lastSyncAt: Date?
}

/// Local cache availability of a message's attachment, used for quiet status indicators in the reader.
enum AttachmentLocalState: Equatable, Sendable {
    case cached
    case remote
    case unavailable
}

/// One attachment of a stored message, for the "largest attachments" list.
struct CachedAttachmentRecord: Sendable, Identifiable, Hashable {
    var accountID: UUID
    var messageID: String
    var partID: String
    var filename: String
    var mimeType: String
    var size: Int64
    /// The attachment's bytes are inside the local `.eml` (the message is stored at Everything or was opened).
    var isStored: Bool
    var subject: String
    var from: String
    var date: Date?
    /// A kept copy of mail removed from the server: its bytes can't be downloaded again.
    var isRemoved = false

    var id: String { "\(accountID.uuidString)|\(messageID)|\(partID)" }
}

/// Where a page of local results ends, newest first with ties broken by index row; the next page starts after it.
struct LocalPagePosition: Hashable, Sendable {
    var date: Double
    var rowID: Int64

    /// Whether `self` sorts before `other` in newest-first order.
    func precedes(_ other: LocalPagePosition) -> Bool {
        date != other.date ? date > other.date : rowID > other.rowID
    }
}

struct LocalSearchHit: Sendable {
    var summary: MailSummary
    var position: LocalPagePosition
}

struct LocalSearchPage: Sendable {
    var hits: [LocalSearchHit] = []
    /// Matching messages in the whole result, counting copies in several folders once.
    var total = 0
}

/// A conversation's newest matching message, keyed by its canonical thread id (the message id when it has none).
struct LocalThreadHit: Sendable {
    var key: String
    var newest: MailSummary
    var matched: Int
    var hasUnread: Bool
    var lastDate: Double
}

struct LocalThreadPage: Sendable {
    var threads: [LocalThreadHit] = []
    var total = 0
}

/// Where a page of conversations ends: newest message date, ties broken by thread key.
struct LocalThreadPosition: Hashable, Sendable {
    var date: Double
    var key: String
}

/// A listing row as the mirror writes it: one message in one folder.
struct MirrorRow: Sendable {
    var summary: MailSummary
    var cc: [String] = []
    var bcc: [String] = []
    var contentKey: String
    var uid: UInt32?
}

/// A folder copy whose content may already be stored under `contentKey` (found through another folder).
struct MirrorMembership: Sendable {
    var id: String
    var mailbox: String
    var uid: UInt32?
    var contentKey: String
    var flags: [String]
    var isUnread: Bool
}

/// A message the mirror should bring up to a higher stored level.
struct ContentCandidate: Sendable, Hashable {
    var contentKey: String
    var messageID: String
    var mailbox: String?
    var uid: UInt32?
    var level: EMLLevel
    var rawSize: Int?
}

final class MailboxCacheStore: @unchecked Sendable {
    static let shared = MailboxCacheStore(directoryURL: Paths.mailboxCacheDirectory, removedDirectoryURL: Paths.removedMailDirectory)
    /// Bump to wipe and rebuild the index; the cached `.eml` files go with it (kept copies of removed mail don't).
    private static let schemaVersion = 11
    /// Body text kept for the search index per message.
    private static let indexedBodyLimit = 200_000
    /// Local folder listing the kept copies of mail the server no longer has. It never exists on the server.
    static let removedFolder = "Removed from Server"
    static let removedIDPrefix = "removed|"

    static func isRemovedID(_ id: String) -> Bool {
        id.hasPrefix(removedIDPrefix)
    }

    let directoryURL: URL
    let databaseURL: URL
    var tagsURL: URL { directoryURL.appendingPathComponent("tags.sqlite") }
    let emlStore: EMLStore
    /// Kept copies of removed mail. Outside the cache folder so wiping or clearing the cache leaves them alone.
    let removedStore: EMLStore

    enum ReadLane: Sendable {
        case interactive
        case background
    }

    /// Selects which SQLite read connection pool a task uses.
    /// UI reads default to `.interactive` (dedicated connection) so background MCP bursts never block UI rendering.
    @TaskLocal static var currentReadLane: ReadLane = .interactive

    private final class ReaderSlot {
        let lock = NSLock()
        var db: OpaquePointer?

        func close() {
            lock.lock()
            if let handle = db {
                sqlite3_close(handle)
                db = nil
            }
            lock.unlock()
        }
    }

    private static let backgroundReaderCount = 4

    private let lock = NSLock()
    private var db: OpaquePointer?
    /// Dedicated read-only connection for interactive UI reads (isolated from MCP background queries and sync writes).
    private let uiReadSlot = ReaderSlot()
    /// Dedicated read-only connection pool for background MCP reads/searches.
    private let backgroundReadSlots: [ReaderSlot] = (0..<backgroundReaderCount).map { _ in ReaderSlot() }
    private let bgRoundRobinLock = NSLock()
    private var bgRoundRobin = 0
    private let notifyLock = NSLock()
    private var notifyPending = false

    init(directoryURL: URL, removedDirectoryURL: URL? = nil) {
        self.directoryURL = directoryURL
        self.databaseURL = directoryURL.appendingPathComponent("mail-index.sqlite")
        self.emlStore = EMLStore(root: directoryURL.appendingPathComponent("mail.noindex", isDirectory: true))
        self.removedStore = EMLStore(root: removedDirectoryURL ?? directoryURL.appendingPathComponent("removed.noindex", isDirectory: true))
        Self.removeLegacyCache(in: directoryURL)
        openAndMigrate()
        openReader()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.segmentSearchIndexIfNeeded()
        }
    }

    private static let segmentedIndexKey = "fts_cjk_segmented"

    /// Search-index rows written before CJK characters were spaced out (see `SearchSegmenter`) are rewritten once.
    /// The scan runs on its own read connection so app reads don't wait; only matching rows take the write lock.
    func segmentSearchIndexIfNeeded() {
        let done = write(true) { db in
            scalarInt("SELECT COUNT(*) FROM index_meta WHERE key = ?1;", [.text(Self.segmentedIndexKey)], on: db) > 0
        }
        guard !done else { return }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return
        }
        defer { sqlite3_close(handle) }
        exec("PRAGMA busy_timeout = 5000;", on: handle)
        let pattern = "*[\u{3040}-\u{30FF}\u{3400}-\u{4DBF}\u{4E00}-\u{9FFF}\u{AC00}-\u{D7AF}\u{F900}-\u{FAFF}]*"
        let sql = """
        SELECT m.account_id, m.message_id
        FROM messages_fts_content f
        JOIN messages m ON m.rowid = f.id
        WHERE f.id > ?1 AND f.id <= ?2
            AND (IFNULL(f.c0, '') || IFNULL(f.c1, '') || IFNULL(f.c2, '') || IFNULL(f.c3, '') || IFNULL(f.c4, '')) GLOB ?3;
        """
        let last = Int64(scalarInt("SELECT IFNULL(MAX(id), 0) FROM messages_fts_content;", [], on: handle))
        var lower: Int64 = 0
        while lower < last {
            let upper = lower + 5000
            var rows: [(account: String, id: String)] = []
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                sqlite3_finalize(stmt)
                return
            }
            sqlite3_bind_int64(stmt, 1, lower)
            sqlite3_bind_int64(stmt, 2, upper)
            bindText(stmt, index: 3, pattern)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let account = columnText(stmt, 0), let id = columnText(stmt, 1) {
                    rows.append((account, id))
                }
            }
            sqlite3_finalize(stmt)
            if !rows.isEmpty {
                let written = write(false) { db in
                    exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
                    for row in rows {
                        refreshFTSLocked(accountID: row.account, messageID: row.id, on: db)
                    }
                    exec("COMMIT;", on: db)
                    return true
                }
                guard written else { return }
            }
            lower = upper
        }
        write(()) { db in
            run("INSERT OR REPLACE INTO index_meta (key, value) VALUES (?1, '1');", [.text(Self.segmentedIndexKey)], on: db)
        }
    }

    deinit {
        close()
    }

    func close() {
        uiReadSlot.close()
        for slot in backgroundReadSlots {
            slot.close()
        }
        lock.lock()
        if let current = db {
            sqlite3_close(current)
            db = nil
        }
        lock.unlock()
    }

    /// The content key for a message: its Message-ID when it has one, so copies in several folders share one `.eml`.
    static func contentKey(rfcMessageID: String?, fallback: String) -> String {
        if let rfcMessageID, !rfcMessageID.isEmpty {
            return "m:" + hashHex(rfcMessageID.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return "id:" + fallback
    }

    static func hashHex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func openReadConnection() -> OpaquePointer? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        exec("PRAGMA busy_timeout = 5000;", on: handle)
        exec("PRAGMA cache_size = -8000;", on: handle)
        exec("ATTACH DATABASE '\(tagsURL.path.replacingOccurrences(of: "'", with: "''"))' AS tagdb;", on: handle)
        return handle
    }

    private func openReader() {
        lock.lock()
        let ready = db != nil
        lock.unlock()
        guard ready else { return }
        if let uiHandle = openReadConnection() {
            uiReadSlot.lock.lock()
            uiReadSlot.db = uiHandle
            uiReadSlot.lock.unlock()
        }
        for slot in backgroundReadSlots {
            if let bgHandle = openReadConnection() {
                slot.lock.lock()
                slot.db = bgHandle
                slot.lock.unlock()
            }
        }
    }

    /// Runs a read on the lane's read-only connection pool (interactive UI vs background workers/MCP),
    /// falling back to the writer connection only if readers couldn't be opened.
    /// Non-main threads always use the background pool so heavy background scans can never stall main-thread UI reads.
    private func read<T>(_ fallback: T, _ body: (OpaquePointer) -> T) -> T {
        if Self.currentReadLane == .background || !Thread.isMainThread {
            bgRoundRobinLock.lock()
            let start = bgRoundRobin
            bgRoundRobin = (bgRoundRobin + 1) % backgroundReadSlots.count
            bgRoundRobinLock.unlock()

            for offset in 0..<backgroundReadSlots.count {
                let slot = backgroundReadSlots[(start + offset) % backgroundReadSlots.count]
                if slot.lock.try() {
                    defer { slot.lock.unlock() }
                    if let handle = slot.db {
                        return body(handle)
                    }
                }
            }
            let fallbackSlot = backgroundReadSlots[start]
            fallbackSlot.lock.lock()
            if let handle = fallbackSlot.db {
                defer { fallbackSlot.lock.unlock() }
                return body(handle)
            }
            fallbackSlot.lock.unlock()
        } else {
            uiReadSlot.lock.lock()
            if let handle = uiReadSlot.db {
                defer { uiReadSlot.lock.unlock() }
                return body(handle)
            }
            uiReadSlot.lock.unlock()
        }

        lock.lock()
        defer { lock.unlock() }
        guard let db else { return fallback }
        return body(db)
    }

    private func write<T>(_ fallback: T, _ body: (OpaquePointer) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return fallback }
        return body(db)
    }

    // MARK: - Folders & Watermarks

    func saveFolders(_ folders: [MailFolderCount], accountID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
        let sql = """
        INSERT INTO folders (account_id, name, remote_id, kind, selectable, messages, unseen, updated_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
        ON CONFLICT(account_id, name) DO UPDATE SET
            remote_id = COALESCE(excluded.remote_id, folders.remote_id),
            kind = excluded.kind,
            selectable = excluded.selectable,
            messages = COALESCE(excluded.messages, folders.messages),
            unseen = COALESCE(excluded.unseen, folders.unseen),
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            let now = Date().timeIntervalSince1970
            for folder in folders {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                let kind = MailboxMatcher.kind(ofName: folder.name).rawValue
                bindText(stmt, index: 1, accountID.uuidString)
                bindText(stmt, index: 2, folder.name)
                bindOptionalText(stmt, index: 3, folder.remoteID)
                bindText(stmt, index: 4, kind)
                sqlite3_bind_int(stmt, 5, folder.selectable ? 1 : 0)
                bindOptionalInt(stmt, index: 6, folder.messages)
                bindOptionalInt(stmt, index: 7, folder.unseen)
                sqlite3_bind_double(stmt, 8, now)
                _ = sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
        exec("COMMIT;", on: db)
    }

    func cachedFolders(accountID: UUID) -> [CachedFolderRecord] {
        read([]) { db in
            let sql = """
            SELECT name, remote_id, kind, selectable, messages, unseen, watermark,
                   synced_count, oldest_synced_at, is_fully_synced, last_synced_at
            FROM folders
            WHERE account_id = ?1
            ORDER BY name COLLATE NOCASE ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)

            var rows: [CachedFolderRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                rows.append(
                    CachedFolderRecord(
                        accountID: accountID,
                        name: columnText(stmt, 0) ?? "",
                        remoteID: columnText(stmt, 1),
                        kind: columnText(stmt, 2) ?? MailboxKind.other.rawValue,
                        selectable: sqlite3_column_int(stmt, 3) != 0,
                        messages: columnOptionalInt(stmt, 4),
                        unseen: columnOptionalInt(stmt, 5),
                        watermark: columnText(stmt, 6),
                        syncedCount: Int(sqlite3_column_int(stmt, 7)),
                        oldestSyncedAt: columnOptionalDate(stmt, 8),
                        isFullySynced: sqlite3_column_int(stmt, 9) != 0,
                        lastSyncedAt: columnOptionalDate(stmt, 10)
                    )
                )
            }
            return rows
        }
    }

    func updateFolderSyncState(
        accountID: UUID,
        folderName: String,
        watermark: String?,
        syncedCount: Int,
        oldestSyncedAt: Date?,
        isFullySynced: Bool
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let kind = MailboxMatcher.kind(ofName: folderName).rawValue
        let now = Date().timeIntervalSince1970
        let sql = """
        INSERT INTO folders (
            account_id, name, kind, selectable, watermark, synced_count,
            oldest_synced_at, is_fully_synced, last_synced_at, updated_at
        )
        VALUES (?1, ?2, ?3, 1, ?4, ?5, ?6, ?7, ?8, ?8)
        ON CONFLICT(account_id, name) DO UPDATE SET
            watermark = COALESCE(excluded.watermark, folders.watermark),
            synced_count = excluded.synced_count,
            oldest_synced_at = CASE
                WHEN folders.oldest_synced_at IS NULL THEN excluded.oldest_synced_at
                WHEN excluded.oldest_synced_at IS NULL THEN folders.oldest_synced_at
                ELSE MIN(folders.oldest_synced_at, excluded.oldest_synced_at)
            END,
            is_fully_synced = MAX(excluded.is_fully_synced, folders.is_fully_synced),
            last_synced_at = excluded.last_synced_at,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, accountID.uuidString)
        bindText(stmt, index: 2, folderName)
        bindText(stmt, index: 3, kind)
        bindOptionalText(stmt, index: 4, watermark)
        sqlite3_bind_int(stmt, 5, Int32(syncedCount))
        bindOptionalDouble(stmt, index: 6, oldestSyncedAt?.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 7, isFullySynced ? 1 : 0)
        sqlite3_bind_double(stmt, 8, now)
        _ = sqlite3_step(stmt)
    }

    /// The UIDVALIDITY and HIGHESTMODSEQ recorded after the folder's last complete IMAP pass.
    func folderMirrorState(accountID: UUID, folder: String) -> (uidValidity: UInt32?, highestModSeq: UInt64?) {
        read((nil, nil)) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT uid_validity, highest_modseq FROM folders WHERE account_id = ?1 AND name = ?2;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return (nil, nil) }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, folder)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return (nil, nil) }
            let validity = sqlite3_column_type(stmt, 0) == SQLITE_NULL ? nil : UInt32(truncatingIfNeeded: sqlite3_column_int64(stmt, 0))
            let modSeq = sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : UInt64(bitPattern: sqlite3_column_int64(stmt, 1))
            return (validity, modSeq)
        }
    }

    func saveFolderMirrorState(accountID: UUID, folder: String, uidValidity: UInt32?, highestModSeq: UInt64?) {
        write(()) { db in
            let sql = """
            INSERT INTO folders (account_id, name, kind, selectable, uid_validity, highest_modseq, updated_at)
            VALUES (?1, ?2, ?3, 1, ?4, ?5, ?6)
            ON CONFLICT(account_id, name) DO UPDATE SET
                uid_validity = excluded.uid_validity,
                highest_modseq = excluded.highest_modseq,
                updated_at = excluded.updated_at;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, folder)
            bindText(stmt, index: 3, MailboxMatcher.kind(ofName: folder).rawValue)
            if let uidValidity { sqlite3_bind_int64(stmt, 4, Int64(uidValidity)) } else { sqlite3_bind_null(stmt, 4) }
            if let highestModSeq { sqlite3_bind_int64(stmt, 5, Int64(bitPattern: highestModSeq)) } else { sqlite3_bind_null(stmt, 5) }
            sqlite3_bind_double(stmt, 6, Date().timeIntervalSince1970)
            _ = sqlite3_step(stmt)
        }
    }

    func accountWatermark(accountID: UUID) -> (watermark: String?, lastCheckedAt: Date?, lastSyncedAt: Date?) {
        read((nil, nil, nil)) { db in
            let sql = "SELECT watermark, last_checked_at, last_synced_at FROM account_sync_state WHERE account_id = ?1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return (nil, nil, nil) }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return (nil, nil, nil) }
            return (
                columnText(stmt, 0),
                columnOptionalDate(stmt, 1),
                columnOptionalDate(stmt, 2)
            )
        }
    }

    func saveAccountWatermark(accountID: UUID, watermark: String?, checkedAt: Date = Date(), syncedAt: Date? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let sql = """
        INSERT INTO account_sync_state (account_id, watermark, last_checked_at, last_synced_at)
        VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT(account_id) DO UPDATE SET
            watermark = COALESCE(excluded.watermark, account_sync_state.watermark),
            last_checked_at = excluded.last_checked_at,
            last_synced_at = COALESCE(excluded.last_synced_at, account_sync_state.last_synced_at);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, accountID.uuidString)
        bindOptionalText(stmt, index: 2, watermark)
        sqlite3_bind_double(stmt, 3, checkedAt.timeIntervalSince1970)
        bindOptionalDouble(stmt, index: 4, syncedAt?.timeIntervalSince1970)
        _ = sqlite3_step(stmt)
        notifyChange()
    }

    // MARK: - Listing rows

    /// Rows from a server search or listing that didn't come through the mirror.
    func saveSummaries(_ summaries: [MailSummary]) {
        guard !summaries.isEmpty else { return }
        lock.lock()
        guard let db else {
            lock.unlock()
            return
        }
        exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
        let now = Date().timeIntervalSince1970
        for summary in summaries {
            let key = Self.contentKey(rfcMessageID: summary.rfcMessageID, fallback: summary.id)
            upsertRowLocked(summary, contentKey: key, uid: nil, now: now, on: db)
        }
        exec("COMMIT;", on: db)
        lock.unlock()
        notifyChange()
    }

    /// Rows the mirror built from header blocks.
    func saveMirrorRows(_ rows: [MirrorRow]) {
        guard !rows.isEmpty else { return }
        lock.lock()
        guard let db else {
            lock.unlock()
            return
        }
        exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
        let now = Date().timeIntervalSince1970
        for row in rows {
            upsertRowLocked(row.summary, cc: row.cc, bcc: row.bcc, contentKey: row.contentKey, uid: row.uid, now: now, on: db)
        }
        exec("COMMIT;", on: db)
        lock.unlock()
        notifyChange()
    }

    /// Adds folder copies of messages already listed elsewhere by copying their envelope. Returns the copies whose
    /// content isn't known yet, so the caller fetches their headers.
    func saveMemberships(accountID: UUID, accountEmail: String, _ items: [MirrorMembership]) -> [MirrorMembership] {
        guard !items.isEmpty else { return [] }
        lock.lock()
        guard let db else {
            lock.unlock()
            return items
        }
        let sql = """
        INSERT INTO messages (
            account_id, message_id, native_id, account_email, thread_id, from_addr, to_json, cc_json, bcc_json,
            subject, date_ts, snippet, is_unread, labels_json, mailbox, mailbox_kind, updated_at, rfc_message_id,
            content_key, uid
        )
        SELECT account_id, ?2, ?3, account_email, thread_id, from_addr, to_json, cc_json, bcc_json,
               subject, date_ts, snippet, ?4, ?5, ?6, ?7, ?8, rfc_message_id, content_key, ?9
        FROM messages WHERE account_id = ?1 AND content_key = ?10 LIMIT 1
        ON CONFLICT(account_id, message_id) DO UPDATE SET
            is_unread = excluded.is_unread,
            labels_json = excluded.labels_json,
            content_key = excluded.content_key,
            uid = excluded.uid,
            updated_at = excluded.updated_at;
        """
        var missing: [MirrorMembership] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            lock.unlock()
            return items
        }
        exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
        let now = Date().timeIntervalSince1970
        for item in items {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, item.id)
            bindText(stmt, index: 3, MessageLocator.parse(item.id).nativeID)
            sqlite3_bind_int(stmt, 4, item.isUnread ? 1 : 0)
            bindText(stmt, index: 5, encodeStringArray(item.flags))
            bindText(stmt, index: 6, item.mailbox)
            bindText(stmt, index: 7, MailboxMatcher.kind(ofName: item.mailbox).rawValue)
            sqlite3_bind_double(stmt, 8, now)
            if let uid = item.uid { sqlite3_bind_int64(stmt, 9, Int64(uid)) } else { sqlite3_bind_null(stmt, 9) }
            bindText(stmt, index: 10, item.contentKey)
            _ = sqlite3_step(stmt)
            if sqlite3_changes(db) > 0 {
                refreshFTSLocked(accountID: accountID.uuidString, messageID: item.id, on: db)
            } else {
                missing.append(item)
            }
        }
        sqlite3_finalize(stmt)
        exec("COMMIT;", on: db)
        lock.unlock()
        if missing.count < items.count { notifyChange() }
        return missing
    }

    /// UID → content key for every row of an IMAP folder.
    func folderUIDs(accountID: UUID, folder: String) -> [UInt32: String] {
        read([:]) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT uid, content_key FROM messages WHERE account_id = ?1 AND mailbox = ?2 AND uid IS NOT NULL;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return [:] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, folder)
            var map: [UInt32: String] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                map[UInt32(truncatingIfNeeded: sqlite3_column_int64(stmt, 0))] = columnText(stmt, 1) ?? ""
            }
            return map
        }
    }

    /// Every server row id of an account with its content key, for providers that list a whole account at once.
    /// Rows in the local removed-mail folder aren't included, so a listing never deletes them.
    func accountRowIDs(accountID: UUID) -> [String: String] {
        read([:]) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT message_id, content_key FROM messages WHERE account_id = ?1 AND mailbox IS NOT ?2;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return [:] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, Self.removedFolder)
            var map: [String: String] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let id = columnText(stmt, 0) { map[id] = columnText(stmt, 1) ?? "" }
            }
            return map
        }
    }

    func updateFlags(accountID: UUID, folder: String, _ changes: [(uid: UInt32, flags: [String])]) {
        guard !changes.isEmpty else { return }
        write(()) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE messages SET is_unread = ?1, labels_json = ?2 WHERE account_id = ?3 AND mailbox = ?4 AND uid = ?5;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return }
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for change in changes {
                sqlite3_reset(stmt)
                let unread = !change.flags.contains { $0.caseInsensitiveCompare("\\Seen") == .orderedSame }
                sqlite3_bind_int(stmt, 1, unread ? 1 : 0)
                bindText(stmt, index: 2, encodeStringArray(change.flags))
                bindText(stmt, index: 3, accountID.uuidString)
                bindText(stmt, index: 4, folder)
                sqlite3_bind_int64(stmt, 5, Int64(change.uid))
                _ = sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
            exec("COMMIT;", on: db)
        }
        notifyChange()
    }

    /// Read state, labels and folder of rows listed by id (providers without IMAP UIDs).
    func updateRowState(accountID: UUID, _ updates: [(id: String, isUnread: Bool, labels: [String], mailbox: String?)]) {
        guard !updates.isEmpty else { return }
        write(()) { db in
            let sql = """
            UPDATE messages SET is_unread = ?1, labels_json = ?2,
                mailbox = COALESCE(?3, mailbox), mailbox_kind = COALESCE(?4, mailbox_kind)
            WHERE account_id = ?5 AND message_id = ?6;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for update in updates {
                sqlite3_reset(stmt)
                sqlite3_bind_int(stmt, 1, update.isUnread ? 1 : 0)
                bindText(stmt, index: 2, encodeStringArray(update.labels))
                bindOptionalText(stmt, index: 3, update.mailbox)
                bindOptionalText(stmt, index: 4, update.mailbox.map { MailboxMatcher.kind(ofName: $0).rawValue })
                bindText(stmt, index: 5, accountID.uuidString)
                bindText(stmt, index: 6, update.id)
                _ = sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
            exec("COMMIT;", on: db)
        }
        notifyChange()
    }

    /// Rows whose message left the folder on the server. Their content stays until `removeOrphanContents`, so a
    /// message moved to another folder keeps its `.eml`.
    func deleteRows(accountID: UUID, folder: String, uids: [UInt32]) {
        guard !uids.isEmpty else { return }
        write(()) { db in
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for sql in [
                "DELETE FROM messages_fts WHERE rowid IN (SELECT rowid FROM messages WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3);",
                "DELETE FROM messages WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3;"
            ] {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
                for uid in uids {
                    sqlite3_reset(stmt)
                    bindText(stmt, index: 1, accountID.uuidString)
                    bindText(stmt, index: 2, folder)
                    sqlite3_bind_int64(stmt, 3, Int64(uid))
                    _ = sqlite3_step(stmt)
                }
                sqlite3_finalize(stmt)
            }
            exec("COMMIT;", on: db)
        }
        notifyChange()
    }

    func deleteRows(accountID: UUID, ids: [String]) {
        guard !ids.isEmpty else { return }
        write(()) { db in
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for id in ids {
                deleteRowLocked(accountID: accountID, id: id, on: db)
            }
            exec("COMMIT;", on: db)
        }
        notifyChange()
    }

    /// Forgets a folder's rows after its UIDVALIDITY changed (every UID in it is now meaningless).
    /// Rows of one folder whose id does (`matching`) or doesn't contain `fragment`.
    func folderRowCount(accountID: UUID, folder: String, idContaining fragment: String, matching: Bool) -> Int {
        read(0) { db in
            scalarInt(
                "SELECT COUNT(*) FROM messages WHERE account_id = ?1 AND mailbox = ?2 AND (instr(message_id, ?3) > 0) = ?4;",
                [.text(accountID.uuidString), .text(folder), .text(fragment), .int(matching ? 1 : 0)],
                on: db
            )
        }
    }

    func deleteFolderRows(accountID: UUID, folder: String) {
        write(()) { db in
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for sql in [
                "DELETE FROM messages_fts WHERE rowid IN (SELECT rowid FROM messages WHERE account_id = ?1 AND mailbox = ?2);",
                "DELETE FROM messages WHERE account_id = ?1 AND mailbox = ?2;",
                "UPDATE folders SET uid_validity = NULL, highest_modseq = NULL WHERE account_id = ?1 AND name = ?2;"
            ] {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
                bindText(stmt, index: 1, accountID.uuidString)
                bindText(stmt, index: 2, folder)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
            exec("COMMIT;", on: db)
        }
        notifyChange()
    }

    // MARK: - Stored content (.eml)

    func contentKey(accountID: UUID, id: String) -> String? {
        read(nil) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT content_key FROM messages WHERE account_id = ?1 AND (message_id = ?2 OR native_id = ?3) LIMIT 1;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, id)
            bindOptionalText(stmt, index: 3, MessageLocator.parse(id).cacheFallbackID)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return columnText(stmt, 0)
        }
    }

    func storedLevel(accountID: UUID, contentKey: String) -> EMLLevel? {
        read(nil) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT level FROM contents WHERE account_id = ?1 AND content_key = ?2;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, contentKey)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return EMLLevel(rawValue: Int(sqlite3_column_int(stmt, 0)))
        }
    }

    /// The stored `.eml` of a listed message and the level it holds.
    func storedEML(accountID: UUID, id: String) -> (data: Data, level: EMLLevel)? {
        let located: (String, EMLLevel, Bool)? = read(nil) { db in
            let sql = """
            SELECT c.eml_path, c.level, c.removed_at IS NOT NULL FROM messages m
            JOIN contents c ON c.account_id = m.account_id AND c.content_key = m.content_key
            WHERE m.account_id = ?1 AND (m.message_id = ?2 OR m.native_id = ?3) LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, id)
            bindOptionalText(stmt, index: 3, MessageLocator.parse(id).cacheFallbackID)
            guard sqlite3_step(stmt) == SQLITE_ROW, let path = columnText(stmt, 0),
                  let level = EMLLevel(rawValue: Int(sqlite3_column_int(stmt, 1))) else { return nil }
            return (path, level, sqlite3_column_int(stmt, 2) != 0)
        }
        guard let (path, level, removed) = located, let data = (removed ? removedStore : emlStore).read(path) else { return nil }
        return (data, level)
    }

    /// Checks whether each attachment of `messageID` is already stored inside a `.full` local `.eml`
    /// (without reading the `.eml` file off disk).
    func attachmentLocalStates(
        accountID: UUID,
        messageID: String,
        attachments: [MailAttachmentMeta]
    ) -> [String: AttachmentLocalState] {
        guard !attachments.isEmpty else { return [:] }
        let isRemoved = Self.isRemovedID(messageID)
        let rowInfo: (level: EMLLevel, removed: Bool, storedParts: Set<String>)? = read(nil) { db in
            let sql = """
            SELECT m.content_key, c.level, c.removed_at IS NOT NULL FROM messages m
            JOIN contents c ON c.account_id = m.account_id AND c.content_key = m.content_key
            WHERE m.account_id = ?1 AND (m.message_id = ?2 OR m.native_id = ?3) LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, messageID)
            bindOptionalText(stmt, index: 3, MessageLocator.parse(messageID).cacheFallbackID)
            guard sqlite3_step(stmt) == SQLITE_ROW,
                  let contentKey = columnText(stmt, 0),
                  let level = EMLLevel(rawValue: Int(sqlite3_column_int(stmt, 1))) else { return nil }
            let removed = sqlite3_column_int(stmt, 2) != 0

            var storedParts: Set<String> = []
            let attSQL = "SELECT part_id FROM attachments WHERE account_id = ?1 AND content_key = ?2 AND stored = 1;"
            var attStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, attSQL, -1, &attStmt, nil) == SQLITE_OK, let attStmt {
                defer { sqlite3_finalize(attStmt) }
                bindText(attStmt, index: 1, accountID.uuidString)
                bindText(attStmt, index: 2, contentKey)
                while sqlite3_step(attStmt) == SQLITE_ROW {
                    if let part = columnText(attStmt, 0) {
                        storedParts.insert(part)
                    }
                }
            }
            return (level, removed, storedParts)
        }

        var states: [String: AttachmentLocalState] = [:]
        for attachment in attachments {
            let section = attachment.id.hasPrefix("imap:")
                ? String(attachment.id.dropFirst("imap:".count))
                : attachment.id
            if let info = rowInfo {
                let isFull = info.level == .full
                let partStored = isFull && (attachment.id.hasPrefix("imap:") || info.storedParts.contains(section) || info.storedParts.contains(attachment.id))
                if partStored {
                    states[attachment.id] = .cached
                } else if isRemoved || info.removed {
                    states[attachment.id] = .unavailable
                } else {
                    states[attachment.id] = .remote
                }
            } else {
                states[attachment.id] = isRemoved ? .unavailable : .remote
            }
        }
        return states
    }

    /// Reads local cache metadata, folder memberships, and RFC 822 header info for one message.
    func messageMetaInfo(accountID: UUID, message: MailMessage) -> MessageMetaInfo {
        struct DBMeta {
            var contentKey: String?
            var nativeID: String?
            var rfcMessageID: String?
            var threadID: String?
            var level: EMLLevel?
            var emlPath: String?
            var emlBytes: Int64?
            var rawSize: Int64?
            var pinned: Bool = false
            var removed: Bool = false
            var updatedAt: Date?
            var folders: [String] = []
            var labels: [String] = []
        }

        let dbMeta: DBMeta? = read(nil) { db in
            let sql = """
            SELECT m.content_key, m.native_id, m.rfc_message_id, m.thread_id, m.mailbox, m.labels_json,
                   c.level, c.eml_path, c.eml_bytes, c.raw_size, c.pinned, c.removed_at, c.updated_at
            FROM messages m
            LEFT JOIN contents c ON c.account_id = m.account_id AND c.content_key = m.content_key
            WHERE m.account_id = ?1 AND (m.message_id = ?2 OR m.native_id = ?3)
            LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, message.id)
            bindOptionalText(stmt, index: 3, MessageLocator.parse(message.id).cacheFallbackID)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

            var meta = DBMeta()
            meta.contentKey = columnText(stmt, 0)
            meta.nativeID = columnText(stmt, 1)
            meta.rfcMessageID = columnText(stmt, 2)
            meta.threadID = columnText(stmt, 3)
            if let mailbox = columnText(stmt, 4), !mailbox.isEmpty {
                meta.folders.append(mailbox)
            }
            if let labelsJSON = columnText(stmt, 5) {
                meta.labels.append(contentsOf: decodeStringArray(labelsJSON))
            }
            if sqlite3_column_type(stmt, 6) != SQLITE_NULL {
                meta.level = EMLLevel(rawValue: Int(sqlite3_column_int(stmt, 6)))
            }
            meta.emlPath = columnText(stmt, 7)
            if sqlite3_column_type(stmt, 8) != SQLITE_NULL {
                meta.emlBytes = sqlite3_column_int64(stmt, 8)
            }
            if sqlite3_column_type(stmt, 9) != SQLITE_NULL {
                meta.rawSize = sqlite3_column_int64(stmt, 9)
            }
            if sqlite3_column_type(stmt, 10) != SQLITE_NULL {
                meta.pinned = sqlite3_column_int(stmt, 10) != 0
            }
            if sqlite3_column_type(stmt, 11) != SQLITE_NULL {
                meta.removed = true
            }
            if sqlite3_column_type(stmt, 12) != SQLITE_NULL {
                meta.updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
            }

            if let contentKey = meta.contentKey, !contentKey.isEmpty {
                let folderSQL = "SELECT mailbox, labels_json FROM messages WHERE account_id = ?1 AND content_key = ?2;"
                var folderStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, folderSQL, -1, &folderStmt, nil) == SQLITE_OK, let folderStmt {
                    defer { sqlite3_finalize(folderStmt) }
                    bindText(folderStmt, index: 1, accountID.uuidString)
                    bindText(folderStmt, index: 2, contentKey)
                    while sqlite3_step(folderStmt) == SQLITE_ROW {
                        if let box = columnText(folderStmt, 0), !box.isEmpty, !meta.folders.contains(box) {
                            meta.folders.append(box)
                        }
                        if let lj = columnText(folderStmt, 1) {
                            for label in decodeStringArray(lj) where !meta.labels.contains(label) {
                                meta.labels.append(label)
                            }
                        }
                    }
                }
            }
            return meta
        }

        var info = MessageMetaInfo(messageID: message.id, accountID: accountID)
        info.rfcMessageID = message.rfcMessageID
        info.threadID = message.threadID
        if let mailbox = message.mailbox, !mailbox.isEmpty {
            info.folders = [mailbox]
        }
        info.labels = message.labels

        if let dbMeta {
            info.contentKey = dbMeta.contentKey
            info.nativeID = dbMeta.nativeID
            if info.rfcMessageID == nil { info.rfcMessageID = dbMeta.rfcMessageID }
            if info.threadID == nil { info.threadID = dbMeta.threadID }
            info.localBytes = dbMeta.emlBytes
            info.serverRawBytes = dbMeta.rawSize
            info.isPinned = dbMeta.pinned
            info.updatedAt = dbMeta.updatedAt
            if !dbMeta.folders.isEmpty { info.folders = dbMeta.folders }
            if !dbMeta.labels.isEmpty {
                var merged = dbMeta.labels
                for label in message.labels where !merged.contains(label) {
                    merged.append(label)
                }
                info.labels = merged
            }
            if let level = dbMeta.level {
                if dbMeta.removed || Self.isRemovedID(message.id) {
                    info.storageLevel = .removedLocalCopy(level)
                } else {
                    switch level {
                    case .headers: info.storageLevel = .headers
                    case .text: info.storageLevel = .text
                    case .full: info.storageLevel = .full
                    }
                }
            }
            if let emlPath = dbMeta.emlPath, !emlPath.isEmpty {
                let store = (dbMeta.removed || Self.isRemovedID(message.id)) ? removedStore : emlStore
                if let prefix = store.readPrefix(emlPath, maxBytes: 65_536) {
                    let parsed = MessageMetaParser.parseHeaderBlock(prefix)
                    info.rawHeaderText = parsed.rawHeaderText
                    info.hasRawSource = true
                    info.authentication = MessageMetaParser.parseAuthentication(headers: parsed.headers)
                    info.replyTo = MessageMetaParser.cleanHeaderValue(parsed.headers["reply-to"])
                    info.returnPath = MessageMetaParser.cleanHeaderValue(parsed.headers["return-path"])
                    info.inReplyTo = MessageMetaParser.cleanHeaderValue(parsed.headers["in-reply-to"])
                    info.listUnsubscribe = MessageMetaParser.cleanHeaderValue(parsed.headers["list-unsubscribe"])
                    if info.rfcMessageID == nil {
                        info.rfcMessageID = MessageMetaParser.cleanHeaderValue(parsed.headers["message-id"])
                    }
                }
            }
        }
        return info
    }

    /// Reads the stored `.eml` source text (capped to keep UI responsive on huge multi-megabyte attachments).
    func rawEMLPreviewText(accountID: UUID, messageID: String, maxBytes: Int = 512_000) -> (text: String, truncated: Bool)? {
        guard let stored = storedEML(accountID: accountID, id: messageID) else { return nil }
        let truncated = stored.data.count > maxBytes
        let slice = truncated ? stored.data.prefix(maxBytes) : stored.data
        let text = String(data: slice, encoding: .utf8)
            ?? String(data: slice, encoding: .isoLatin1)
            ?? ""
        return (text, truncated)
    }

    // MARK: - Account Directory (Overview)

    /// Deduplicated message rows (one per `content_key`) for building an account's Services & Contacts overview.
    func directoryMessageRows(accountID: UUID, includeSpamAndTrash: Bool) -> [AccountDirectoryMessageRow] {
        read([]) { db in
            let filterClause = includeSpamAndTrash
                ? ""
                : """
                  AND m.content_key NOT IN (
                      SELECT content_key FROM messages
                      WHERE account_id = ?1 AND mailbox_kind IN ('spam', 'trash')
                  )
                  """
            let sql = """
            SELECT m.content_key, m.from_addr, m.to_json, m.cc_json, m.date_ts, m.mailbox_kind, m.is_unread
            FROM messages m
            WHERE m.account_id = ?1
            \(filterClause)
            ORDER BY CASE m.mailbox_kind
                WHEN 'inbox' THEN 0
                WHEN 'sent' THEN 1
                WHEN 'archive' THEN 2
                WHEN 'all' THEN 3
                ELSE 4
            END, m.date_ts DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)

            var seenKeys: Set<String> = []
            var rows: [AccountDirectoryMessageRow] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let contentKey = columnText(stmt, 0), !contentKey.isEmpty else { continue }
                guard seenKeys.insert(contentKey).inserted else { continue }
                let from = columnText(stmt, 1) ?? ""
                let to = decodeStringArray(columnText(stmt, 2))
                let cc = decodeStringArray(columnText(stmt, 3))
                let date = sqlite3_column_type(stmt, 4) == SQLITE_NULL
                    ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                let kind = columnText(stmt, 5)
                let isUnread = sqlite3_column_int(stmt, 6) != 0
                rows.append(AccountDirectoryMessageRow(
                    contentKey: contentKey,
                    from: from,
                    to: to,
                    cc: cc,
                    date: date,
                    mailboxKind: kind,
                    isUnread: isUnread
                ))
            }
            return rows
        }
    }

    /// Deduplicated messages (newest first) involving any email address in `addresses` for an account's directory drill-down.
    func directoryMessages(
        accountID: UUID,
        accountEmail: String,
        addresses: Set<String>,
        includeSpamAndTrash: Bool,
        limit: Int = 500
    ) -> [MailSummary] {
        guard !addresses.isEmpty else { return [] }
        let normalizedTargets = Set(addresses.map { $0.lowercased() })
        let selfEmail = accountEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return read([]) { db in
            let filterClause = includeSpamAndTrash
                ? ""
                : """
                  AND m.content_key NOT IN (
                      SELECT content_key FROM messages
                      WHERE account_id = ?1 AND mailbox_kind IN ('spam', 'trash')
                  )
                  """
            let sql = """
            SELECT m.content_key, m.message_id, m.account_email, m.thread_id, m.from_addr, m.to_json, m.cc_json,
                   m.subject, m.date_ts, m.snippet, m.is_unread, m.labels_json, m.mailbox, m.mailbox_kind, m.rfc_message_id
            FROM messages m
            WHERE m.account_id = ?1
            \(filterClause)
            ORDER BY m.date_ts DESC,
                CASE m.mailbox_kind
                    WHEN 'inbox' THEN 0
                    WHEN 'sent' THEN 1
                    WHEN 'archive' THEN 2
                    WHEN 'all' THEN 3
                    ELSE 4
                END;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)

            var seenKeys: Set<String> = []
            var results: [MailSummary] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let contentKey = columnText(stmt, 0), !contentKey.isEmpty else { continue }
                guard !seenKeys.contains(contentKey) else { continue }
                let from = columnText(stmt, 4) ?? ""
                let to = decodeStringArray(columnText(stmt, 5))
                let cc = decodeStringArray(columnText(stmt, 6))
                let kind = columnText(stmt, 13)

                let parsedFrom = AccountDirectoryClassifier.parseAddress(from)
                let isSentBySelf = (parsedFrom?.email == selfEmail) || (kind == "sent")
                let matches: Bool
                if isSentBySelf {
                    matches = (to + cc).contains { raw in
                        guard let email = AccountDirectoryClassifier.parseAddress(raw)?.email else { return false }
                        return normalizedTargets.contains(email)
                    }
                } else {
                    matches = parsedFrom.map { normalizedTargets.contains($0.email) } ?? false
                }
                guard matches else { continue }
                seenKeys.insert(contentKey)

                guard let id = columnText(stmt, 1) else { continue }
                let email = columnText(stmt, 2) ?? accountEmail
                let threadID = columnText(stmt, 3)
                let subject = columnText(stmt, 7) ?? ""
                let date = sqlite3_column_type(stmt, 8) == SQLITE_NULL
                    ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
                let snippet = columnText(stmt, 9) ?? ""
                let isUnread = sqlite3_column_int(stmt, 10) != 0
                let labels = decodeStringArray(columnText(stmt, 11))
                let mailbox = columnText(stmt, 12)
                let rfcID = columnText(stmt, 14)

                results.append(MailSummary(
                    id: id,
                    accountID: accountID,
                    accountEmail: email,
                    threadID: threadID,
                    from: from,
                    to: to,
                    subject: subject,
                    date: date,
                    snippet: snippet,
                    isUnread: isUnread,
                    labels: labels,
                    mailbox: mailbox,
                    mailboxKind: kind,
                    rfcMessageID: rfcID
                ))
                if results.count >= limit { break }
            }
            return results
        }
    }

    /// Writes a message's `.eml` and indexes its text. `attachments` replaces the attachment list when given;
    /// otherwise a full `.eml` lists what it contains and lower levels keep the list they had.
    @discardableResult
    func saveContent(
        accountID: UUID,
        contentKey: String,
        eml: Data,
        level: EMLLevel,
        rawSize: Int? = nil,
        attachments: [MailAttachmentMeta]? = nil,
        pinned: Bool = false
    ) -> Bool {
        var bodyText = ""
        var html: String?
        var listed = attachments
        var omitted: Set<String> = []
        if level >= .text {
            let parsed = MIMEParser.parse(raw: eml)
            bodyText = String(parsed.text.prefix(Self.indexedBodyLimit))
            html = parsed.html
            if level == .full {
                if listed == nil { listed = parsed.attachments }
                omitted = MIMEParser.omittedAttachmentIDs(raw: eml)
            }
        }
        guard let written = try? emlStore.write(eml, accountID: accountID, contentKey: contentKey) else { return false }

        lock.lock()
        guard let db else {
            lock.unlock()
            return false
        }
        exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
        var previousPath: String?
        var previousWasRemoved = false
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT eml_path, removed_at IS NOT NULL FROM contents WHERE account_id = ?1 AND content_key = ?2;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, contentKey)
            if sqlite3_step(stmt) == SQLITE_ROW {
                previousPath = columnText(stmt, 0)
                previousWasRemoved = sqlite3_column_int(stmt, 1) != 0
            }
            sqlite3_finalize(stmt)
        }
        let upsert = """
        INSERT INTO contents (account_id, content_key, level, eml_path, eml_bytes, raw_size, body_text, pinned, updated_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
        ON CONFLICT(account_id, content_key) DO UPDATE SET
            level = excluded.level,
            eml_path = excluded.eml_path,
            eml_bytes = excluded.eml_bytes,
            raw_size = COALESCE(excluded.raw_size, contents.raw_size),
            body_text = excluded.body_text,
            pinned = MAX(contents.pinned, excluded.pinned),
            removed_at = NULL,
            updated_at = excluded.updated_at;
        """
        var upStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, upsert, -1, &upStmt, nil) == SQLITE_OK, let upStmt {
            bindText(upStmt, index: 1, accountID.uuidString)
            bindText(upStmt, index: 2, contentKey)
            sqlite3_bind_int(upStmt, 3, Int32(level.rawValue))
            bindText(upStmt, index: 4, written.path)
            sqlite3_bind_int64(upStmt, 5, Int64(written.bytes))
            bindOptionalInt(upStmt, index: 6, rawSize ?? (level == .full ? eml.count : nil))
            bindText(upStmt, index: 7, bodyText)
            sqlite3_bind_int(upStmt, 8, pinned ? 1 : 0)
            sqlite3_bind_double(upStmt, 9, Date().timeIntervalSince1970)
            _ = sqlite3_step(upStmt)
            sqlite3_finalize(upStmt)
        }
        if let listed {
            replaceAttachmentsLocked(accountID: accountID, contentKey: contentKey, listed, stored: level == .full, on: db)
        } else {
            run("UPDATE attachments SET stored = ?3 WHERE account_id = ?1 AND content_key = ?2;", [.text(accountID.uuidString), .text(contentKey), .int(level == .full ? 1 : 0)], on: db)
        }
        for partID in omitted {
            run("UPDATE attachments SET stored = 0 WHERE account_id = ?1 AND content_key = ?2 AND part_id = ?3;", [.text(accountID.uuidString), .text(contentKey), .text(partID)], on: db)
        }
        if level >= .text {
            let subject = scalarText("SELECT subject FROM messages WHERE account_id = ?1 AND content_key = ?2 LIMIT 1;", [.text(accountID.uuidString), .text(contentKey)], on: db) ?? ""
            let preview = MailText.preview(body: bodyText, html: html, subject: subject)
            run("UPDATE messages SET snippet = ?3 WHERE account_id = ?1 AND content_key = ?2 AND snippet = '';", [.text(accountID.uuidString), .text(contentKey), .text(preview)], on: db)
        }
        for messageID in rowIDsLocked(accountID: accountID.uuidString, contentKey: contentKey, on: db) {
            refreshFTSLocked(accountID: accountID.uuidString, messageID: messageID, on: db)
        }
        exec("COMMIT;", on: db)
        lock.unlock()
        if let previousPath {
            if previousWasRemoved {
                removedStore.delete(previousPath)
            } else if previousPath != written.path {
                emlStore.delete(previousPath)
            }
        }
        notifyChange()
        return true
    }

    /// Replaces the bytes of a stored message's attachments with placeholders. The message keeps its level, so sync
    /// doesn't fetch them again; opening one downloads the message again. Returns the bytes freed.
    @discardableResult
    func omitAttachments(accountID: UUID, contentKey: String, partIDs: Set<String>) -> Int64 {
        let located: (path: String, level: Int, removed: Bool, rawSize: Int?)? = read(nil) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT eml_path, level, removed_at IS NOT NULL, raw_size FROM contents WHERE account_id = ?1 AND content_key = ?2;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, contentKey)
            guard sqlite3_step(stmt) == SQLITE_ROW, let path = columnText(stmt, 0) else { return nil }
            return (path, Int(sqlite3_column_int(stmt, 1)), sqlite3_column_int(stmt, 2) != 0, columnOptionalInt(stmt, 3))
        }
        // Kept copies of removed mail are the only copy left.
        guard let located, located.level == EMLLevel.full.rawValue, !located.removed,
              let data = emlStore.read(located.path) else { return 0 }
        let sections = Set(partIDs.map { $0.hasPrefix("imap:") ? String($0.dropFirst("imap:".count)) : $0 })
        guard let slim = MIMEParser.omitting(raw: data, sections: sections),
              saveContent(accountID: accountID, contentKey: contentKey, eml: slim, level: .full, rawSize: located.rawSize ?? data.count) else { return 0 }
        return Int64(data.count - slim.count)
    }

    /// Messages whose stored file holds attachment bytes, with those attachments; kept copies of removed mail are left out.
    func contentsWithStoredAttachments(accountID: UUID? = nil) -> [(accountID: UUID, contentKey: String, partIDs: Set<String>)] {
        read([]) { db in
            let sql = """
            SELECT a.account_id, a.content_key, a.part_id FROM attachments a
            JOIN contents c ON c.account_id = a.account_id AND c.content_key = a.content_key
            WHERE a.stored = 1 AND c.level = 3 AND c.removed_at IS NULL AND (?1 IS NULL OR a.account_id = ?1);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindOptionalText(stmt, index: 1, accountID?.uuidString)
            var grouped: [String: (accountID: UUID, contentKey: String, partIDs: Set<String>)] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let account = columnText(stmt, 0).flatMap(UUID.init(uuidString:)),
                      let key = columnText(stmt, 1), let part = columnText(stmt, 2) else { continue }
                grouped["\(account.uuidString)|\(key)", default: (account, key, [])].partIDs.insert(part)
            }
            return Array(grouped.values)
        }
    }

    /// Stored messages below `level`, newest first, with one folder copy each to fetch them through.
    func contentCandidates(accountID: UUID, below level: EMLLevel, excluding: Set<String> = [], limit: Int) -> [ContentCandidate] {
        read([]) { db in
            let sql = """
            SELECT c.content_key, c.level, c.raw_size, m.message_id, m.mailbox, m.uid, MAX(COALESCE(m.date_ts, 0))
            FROM contents c
            JOIN messages m ON m.account_id = c.account_id AND m.content_key = c.content_key
            WHERE c.account_id = ?1 AND c.level < ?2 AND c.removed_at IS NULL
            GROUP BY c.content_key
            ORDER BY MAX(COALESCE(m.date_ts, 0)) DESC
            LIMIT ?3;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            sqlite3_bind_int(stmt, 2, Int32(level.rawValue))
            sqlite3_bind_int(stmt, 3, Int32(max(limit, 1) + excluding.count))
            var rows: [ContentCandidate] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let key = columnText(stmt, 0) ?? ""
                if excluding.contains(key) { continue }
                rows.append(ContentCandidate(
                    contentKey: key,
                    messageID: columnText(stmt, 3) ?? "",
                    mailbox: columnText(stmt, 4),
                    uid: sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : UInt32(truncatingIfNeeded: sqlite3_column_int64(stmt, 5)),
                    level: EMLLevel(rawValue: Int(sqlite3_column_int(stmt, 1))) ?? .headers,
                    rawSize: columnOptionalInt(stmt, 2)
                ))
                if rows.count >= limit { break }
            }
            return rows
        }
    }

    struct DowngradedContentItem: Sendable {
        var contentKey: String
        var emlPath: String
        var emlBytes: Int
        var previousPath: String
        var level: EMLLevel
    }

    /// Batch-updates downgraded `.eml` rows in a single WAL transaction.
    /// Downgrading `.full` -> `.text` only strips attachment bytes, so existing `body_text` and FTS rows stay valid
    /// without re-parsing MIME or rewriting the FTS5 inverted index.
    func applyDowngrades(accountID: UUID, items: [DowngradedContentItem]) {
        guard !items.isEmpty else { return }
        let accountKey = accountID.uuidString
        let now = Date().timeIntervalSince1970

        lock.lock()
        guard let db else {
            lock.unlock()
            return
        }
        exec("BEGIN IMMEDIATE TRANSACTION;", on: db)

        var keepBodyStmt: OpaquePointer?
        let keepBodySQL = """
        UPDATE contents
        SET level = ?3, eml_path = ?4, eml_bytes = ?5, updated_at = ?6
        WHERE account_id = ?1 AND content_key = ?2;
        """
        _ = sqlite3_prepare_v2(db, keepBodySQL, -1, &keepBodyStmt, nil)

        var clearBodyStmt: OpaquePointer?
        let clearBodySQL = """
        UPDATE contents
        SET level = ?3, eml_path = ?4, eml_bytes = ?5, body_text = '', updated_at = ?6
        WHERE account_id = ?1 AND content_key = ?2;
        """
        _ = sqlite3_prepare_v2(db, clearBodySQL, -1, &clearBodyStmt, nil)

        var attStmt: OpaquePointer?
        let attSQL = "UPDATE attachments SET stored = 0 WHERE account_id = ?1 AND content_key = ?2;"
        _ = sqlite3_prepare_v2(db, attSQL, -1, &attStmt, nil)

        for item in items {
            let targetStmt = item.level == .headers ? clearBodyStmt : keepBodyStmt
            if let stmt = targetStmt {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindText(stmt, index: 1, accountKey)
                bindText(stmt, index: 2, item.contentKey)
                sqlite3_bind_int(stmt, 3, Int32(item.level.rawValue))
                bindText(stmt, index: 4, item.emlPath)
                sqlite3_bind_int64(stmt, 5, Int64(item.emlBytes))
                sqlite3_bind_double(stmt, 6, now)
                _ = sqlite3_step(stmt)
            }
            if item.level < .full, let attStmt {
                sqlite3_reset(attStmt)
                sqlite3_clear_bindings(attStmt)
                bindText(attStmt, index: 1, accountKey)
                bindText(attStmt, index: 2, item.contentKey)
                _ = sqlite3_step(attStmt)
            }
            if item.level == .headers {
                for messageID in rowIDsLocked(accountID: accountKey, contentKey: item.contentKey, on: db) {
                    refreshFTSLocked(accountID: accountKey, messageID: messageID, on: db)
                }
            }
        }

        if let keepBodyStmt { sqlite3_finalize(keepBodyStmt) }
        if let clearBodyStmt { sqlite3_finalize(clearBodyStmt) }
        if let attStmt { sqlite3_finalize(attStmt) }

        exec("COMMIT;", on: db)
        lock.unlock()

        for item in items where !item.previousPath.isEmpty && item.previousPath != item.emlPath {
            emlStore.delete(item.previousPath)
        }
        notifyChange()
    }

    /// Stored messages above `level` that weren't opened, for re-storing at the lower level.
    func contentsAbove(
        accountID: UUID,
        level: EMLLevel,
        limit: Int,
        excluding: Set<String> = []
    ) -> [(contentKey: String, path: String)] {
        read([]) { db in
            let fetchLimit = max(limit, 1) + excluding.count
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT content_key, eml_path FROM contents WHERE account_id = ?1 AND level > ?2 AND pinned = 0 AND removed_at IS NULL LIMIT ?3;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            sqlite3_bind_int(stmt, 2, Int32(level.rawValue))
            sqlite3_bind_int(stmt, 3, Int32(fetchLimit))
            var rows: [(String, String)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let key = columnText(stmt, 0) ?? ""
                if excluding.contains(key) { continue }
                rows.append((key, columnText(stmt, 1) ?? ""))
                if rows.count >= max(limit, 1) { break }
            }
            return rows
        }
    }

    /// How many listed messages are stored below `level`, for progress.
    func pendingContentCount(accountID: UUID, below level: EMLLevel) -> Int {
        read(0) { db in
            scalarInt(
                """
                SELECT COUNT(*) FROM contents c WHERE c.account_id = ?1 AND c.level < ?2 AND c.removed_at IS NULL
                AND EXISTS (SELECT 1 FROM messages m WHERE m.account_id = c.account_id AND m.content_key = c.content_key);
                """,
                [.text(accountID.uuidString), .int(level.rawValue)],
                on: db
            )
        }
    }

    /// Whether the account has messages stored below or (unopened) above `level`.
    func hasPendingContent(accountID: UUID, level: EMLLevel) -> Bool {
        read(false) { db in
            let sql = "SELECT EXISTS(SELECT 1 FROM contents WHERE account_id = ?1 AND removed_at IS NULL AND (level < ?2 OR (level > ?2 AND pinned = 0)));"
            return scalarInt(sql, [.text(accountID.uuidString), .int(level.rawValue)], on: db) != 0
        }
    }

    /// Settles stored content after a complete mirror pass. Content no folder lists any more is gone from the
    /// server: it's deleted, or with `keepRemoved` its file moves to `removedStore` and a row in `removedFolder`
    /// lists it. A kept copy whose message is listed on the server again moves back. Returns how many were deleted or kept.
    @discardableResult
    func removeOrphanContents(accountID: UUID, keepRemoved: Bool = false) -> Int {
        let account = accountID.uuidString
        var deletedPaths: [String] = []
        let settled: Int = write(0) { db in
            var restored = 0
            let returning = rows(
                """
                SELECT c.content_key, c.eml_path FROM contents c
                WHERE c.account_id = ?1 AND c.removed_at IS NOT NULL AND EXISTS (
                    SELECT 1 FROM messages m WHERE m.account_id = c.account_id AND m.content_key = c.content_key AND m.mailbox IS NOT ?2
                );
                """,
                [.text(account), .text(Self.removedFolder)],
                on: db
            )
            let orphans = rows(
                """
                SELECT c.content_key, c.eml_path FROM contents c
                WHERE c.account_id = ?1 AND c.removed_at IS NULL AND NOT EXISTS (
                    SELECT 1 FROM messages m WHERE m.account_id = c.account_id AND m.content_key = c.content_key
                );
                """,
                [.text(account)],
                on: db
            )
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for (key, path) in returning {
                removedStore.move(path, to: emlStore)
                run("UPDATE contents SET removed_at = NULL WHERE account_id = ?1 AND content_key = ?2;", [.text(account), .text(key)], on: db)
                restored += 1
            }
            let staleRemovedRows = """
            SELECT m.rowid FROM messages m JOIN contents c ON c.account_id = m.account_id AND c.content_key = m.content_key
            WHERE m.account_id = ?1 AND m.mailbox = ?2 AND c.removed_at IS NULL
            """
            run("DELETE FROM messages_fts WHERE rowid IN (\(staleRemovedRows));", [.text(account), .text(Self.removedFolder)], on: db)
            run("DELETE FROM messages WHERE rowid IN (\(staleRemovedRows));", [.text(account), .text(Self.removedFolder)], on: db)

            let now = Date().timeIntervalSince1970
            let accountEmail = scalarText("SELECT account_email FROM messages WHERE account_id = ?1 AND account_email != '' LIMIT 1;", [.text(account)], on: db) ?? ""
            for (key, path) in orphans {
                if keepRemoved, let eml = emlStore.read(path), emlStore.move(path, to: removedStore) {
                    run("UPDATE contents SET removed_at = ?3 WHERE account_id = ?1 AND content_key = ?2;", [.text(account), .text(key), .double(now)], on: db)
                    let body = scalarText("SELECT body_text FROM contents WHERE account_id = ?1 AND content_key = ?2;", [.text(account), .text(key)], on: db) ?? ""
                    insertRemovedRowLocked(accountID: accountID, accountEmail: accountEmail, contentKey: key, eml: eml, bodyText: body, now: now, on: db)
                } else {
                    run("DELETE FROM contents WHERE account_id = ?1 AND content_key = ?2;", [.text(account), .text(key)], on: db)
                    run("DELETE FROM attachments WHERE account_id = ?1 AND content_key = ?2;", [.text(account), .text(key)], on: db)
                    deletedPaths.append(path)
                }
            }
            refreshRemovedFolderLocked(accountID: account, now: now, on: db)
            exec("COMMIT;", on: db)
            return orphans.count + restored
        }
        for path in deletedPaths {
            emlStore.delete(path)
        }
        if settled > 0 { notifyChange() }
        return settled
    }

    /// Deletes kept copies of removed mail: one message, one account's, or every account's.
    func deleteRemoved(accountID: UUID? = nil, id: String? = nil) {
        var paths: [String] = []
        write(()) { db in
            var sql = """
            SELECT DISTINCT c.account_id, c.content_key, c.eml_path FROM contents c
            WHERE c.removed_at IS NOT NULL
            """
            var bindings: [SQLBindValue] = []
            if let accountID {
                bindings.append(.text(accountID.uuidString))
                sql += " AND c.account_id = ?\(bindings.count)"
            }
            if let id {
                bindings.append(.text(id))
                sql += " AND c.content_key IN (SELECT content_key FROM messages m WHERE m.account_id = c.account_id AND m.message_id = ?\(bindings.count))"
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql + ";", -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            bind(bindings, to: stmt)
            var found: [(account: String, key: String, path: String)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                found.append((columnText(stmt, 0) ?? "", columnText(stmt, 1) ?? "", columnText(stmt, 2) ?? ""))
            }
            sqlite3_finalize(stmt)
            guard !found.isEmpty else { return }
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            var accounts = Set<String>()
            for item in found {
                let keyed: [SQLBindValue] = [.text(item.account), .text(item.key)]
                run("DELETE FROM messages_fts WHERE rowid IN (SELECT rowid FROM messages WHERE account_id = ?1 AND content_key = ?2);", keyed, on: db)
                run("DELETE FROM messages WHERE account_id = ?1 AND content_key = ?2;", keyed, on: db)
                run("DELETE FROM contents WHERE account_id = ?1 AND content_key = ?2;", keyed, on: db)
                run("DELETE FROM attachments WHERE account_id = ?1 AND content_key = ?2;", keyed, on: db)
                paths.append(item.path)
                accounts.insert(item.account)
            }
            let now = Date().timeIntervalSince1970
            for account in accounts {
                refreshRemovedFolderLocked(accountID: account, now: now, on: db)
            }
            exec("COMMIT;", on: db)
        }
        for path in paths {
            removedStore.delete(path)
        }
        if !paths.isEmpty { notifyChange() }
    }

    private func insertRemovedRowLocked(accountID: UUID, accountEmail: String, contentKey: String, eml: Data, bodyText: String, now: Double, on db: OpaquePointer) {
        let envelope = EML.envelope(of: eml)
        let subject = envelope.subject.isEmpty ? "(no subject)" : envelope.subject
        let summary = MailSummary(
            id: Self.removedIDPrefix + contentKey,
            accountID: accountID,
            accountEmail: accountEmail,
            threadID: envelope.threadKey,
            from: envelope.from,
            to: envelope.to,
            subject: subject,
            date: envelope.date,
            snippet: bodyText.isEmpty ? "" : MailText.preview(body: bodyText, html: nil, subject: subject),
            isUnread: false,
            labels: [],
            mailbox: Self.removedFolder,
            mailboxKind: MailboxKind.other.rawValue,
            rfcMessageID: envelope.messageID
        )
        upsertRowLocked(summary, cc: envelope.cc, bcc: envelope.bcc, contentKey: contentKey, uid: nil, now: now, on: db)
    }

    /// Keeps the local removed-mail folder listed while it holds messages, with its count.
    private func refreshRemovedFolderLocked(accountID: String, now: Double, on db: OpaquePointer) {
        let count = scalarInt("SELECT COUNT(*) FROM messages WHERE account_id = ?1 AND mailbox = ?2;", [.text(accountID), .text(Self.removedFolder)], on: db)
        if count == 0 {
            run("DELETE FROM folders WHERE account_id = ?1 AND name = ?2;", [.text(accountID), .text(Self.removedFolder)], on: db)
            return
        }
        run(
            """
            INSERT INTO folders (account_id, name, kind, selectable, messages, unseen, synced_count, is_fully_synced, last_synced_at, updated_at)
            VALUES (?1, ?2, ?3, 1, ?4, 0, ?4, 1, ?5, ?5)
            ON CONFLICT(account_id, name) DO UPDATE SET
                messages = excluded.messages, synced_count = excluded.synced_count, is_fully_synced = 1,
                last_synced_at = excluded.last_synced_at, updated_at = excluded.updated_at;
            """,
            [.text(accountID), .text(Self.removedFolder), .text(MailboxKind.other.rawValue), .int(count), .double(now)],
            on: db
        )
    }

    /// Lists kept copies again from their files, after the index was wiped or cleared.
    private func reindexRemovedLocked(accountID: UUID?, on db: OpaquePointer) {
        let files = removedStore.allFiles(accountID: accountID)
        guard !files.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        var accounts = Set<UUID>()
        exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
        for file in files {
            guard let eml = removedStore.read(file.path) else { continue }
            let account = file.accountID.uuidString
            let known = scalarInt("SELECT COUNT(*) FROM contents WHERE account_id = ?1 AND eml_path = ?2 AND removed_at IS NOT NULL;", [.text(account), .text(file.path)], on: db)
            if known > 0 { continue }
            let envelope = EML.envelope(of: eml)
            let fileName = (file.path as NSString).lastPathComponent
            let key = Self.contentKey(rfcMessageID: envelope.messageID, fallback: "file:" + fileName)
            if scalarInt("SELECT COUNT(*) FROM contents WHERE account_id = ?1 AND content_key = ?2;", [.text(account), .text(key)], on: db) > 0 { continue }
            let level = EML.storedLevel(eml)
            var bodyText = ""
            var attachments: [MailAttachmentMeta] = []
            if level >= .text {
                let parsed = MIMEParser.parse(raw: eml)
                bodyText = String(parsed.text.prefix(Self.indexedBodyLimit))
                if level == .full { attachments = parsed.attachments }
            }
            run(
                """
                INSERT INTO contents (account_id, content_key, level, eml_path, eml_bytes, raw_size, body_text, pinned, removed_at, updated_at)
                VALUES (?1, ?2, ?3, ?4, ?5, NULL, ?6, 0, ?7, ?7);
                """,
                [.text(account), .text(key), .int(level.rawValue), .text(file.path), .int(eml.count), .text(bodyText), .double(now)],
                on: db
            )
            if !attachments.isEmpty {
                replaceAttachmentsLocked(accountID: file.accountID, contentKey: key, attachments, stored: true, on: db)
            }
            insertRemovedRowLocked(accountID: file.accountID, accountEmail: "", contentKey: key, eml: eml, bodyText: bodyText, now: now, on: db)
            accounts.insert(file.accountID)
        }
        for account in accounts {
            refreshRemovedFolderLocked(accountID: account.uuidString, now: now, on: db)
        }
        exec("COMMIT;", on: db)
    }

    /// Rows from a provider that returned parsed messages rather than their source (thread fetches, drafts).
    /// They're stored as text-level `.eml` with a rebuilt header block, unless a fuller copy is already stored.
    func saveMessage(_ message: MailMessage) {
        saveMessages([message])
    }

    func saveMessages(_ messages: [MailMessage]) {
        guard !messages.isEmpty else { return }
        var pending: [(MailMessage, String)] = []
        write(()) { db in
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            let now = Date().timeIntervalSince1970
            for message in messages {
                let summary = MailSummary(
                    id: message.id,
                    accountID: message.accountID,
                    accountEmail: message.accountEmail,
                    threadID: message.threadID,
                    from: message.from,
                    to: message.to,
                    subject: message.subject,
                    date: message.date,
                    snippet: "",
                    isUnread: message.isUnread,
                    labels: message.labels,
                    mailbox: message.mailbox,
                    mailboxKind: message.mailboxKind,
                    rfcMessageID: message.rfcMessageID
                )
                let existingKey = scalarText(
                    "SELECT content_key FROM messages WHERE account_id = ?1 AND message_id = ?2;",
                    [.text(message.accountID.uuidString), .text(message.id)],
                    on: db
                )
                let key = existingKey ?? Self.contentKey(rfcMessageID: message.rfcMessageID, fallback: message.id)
                upsertRowLocked(summary, cc: message.cc, bcc: message.bcc, contentKey: key, uid: nil, now: now, on: db)
                let level = scalarInt(
                    "SELECT level FROM contents WHERE account_id = ?1 AND content_key = ?2;",
                    [.text(message.accountID.uuidString), .text(key)],
                    on: db
                )
                if level < EMLLevel.text.rawValue { pending.append((message, key)) }
            }
            exec("COMMIT;", on: db)
        }
        for (message, key) in pending {
            let header = EML.synthesizedHeaderBlock(
                from: message.from, to: message.to, cc: message.cc, subject: message.subject,
                date: message.date, messageID: message.rfcMessageID
            )
            let eml = EML.textOnly(headerBlock: header, text: message.body, html: message.bodyHTML, omitted: message.attachments)
            saveContent(accountID: message.accountID, contentKey: key, eml: eml, level: .text, attachments: message.attachments)
        }
        notifyChange()
    }

    func addBandwidthUsage(accountID: UUID, bytes: Int64) {
        guard bytes > 0 else { return }
        lock.lock()
        guard let db else {
            lock.unlock()
            return
        }
        let dayKey = Self.utcDayKey()
        let sql = """
        INSERT INTO account_bandwidth (account_id, day_key, bytes_downloaded)
        VALUES (?1, ?2, ?3)
        ON CONFLICT(account_id, day_key) DO UPDATE SET
            bytes_downloaded = account_bandwidth.bytes_downloaded + excluded.bytes_downloaded;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, dayKey)
            sqlite3_bind_int64(stmt, 3, bytes)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        lock.unlock()
    }

    func dailyBandwidthBytes(accountID: UUID) -> Int64 {
        read(0) { db in
            return dailyBandwidthBytesLocked(accountID: accountID.uuidString, on: db)
        }
    }

    private func dailyBandwidthBytesLocked(accountID: String, on db: OpaquePointer) -> Int64 {
        let dayKey = Self.utcDayKey()
        let sql = "SELECT bytes_downloaded FROM account_bandwidth WHERE account_id = ?1 AND day_key = ?2 LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, accountID)
        bindText(stmt, index: 2, dayKey)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    private static func utcDayKey() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    /// The message with its body, when its stored `.eml` holds at least the text. A kept copy of removed mail is
    /// returned whatever it holds, since the server can't fill in the rest.
    func getMessage(accountID: UUID, id: String) -> MailMessage? {
        typealias Row = (message: MailMessage, path: String, key: String, removed: Bool, level: Int)
        let row: Row? = read(nil) { db in
            let sql = """
            SELECT m.message_id, m.account_email, m.thread_id, m.from_addr, m.to_json,
                   m.cc_json, m.bcc_json, m.subject, m.date_ts, m.is_unread, m.labels_json,
                   m.mailbox, m.mailbox_kind, c.eml_path, c.content_key, m.rfc_message_id,
                   c.removed_at IS NOT NULL, c.level
            FROM messages m
            INNER JOIN contents c
                ON m.account_id = c.account_id AND m.content_key = c.content_key
            WHERE m.account_id = ?1 AND (m.message_id = ?2 OR m.native_id = ?3) AND (c.level >= 2 OR m.mailbox = ?4)
            LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, id)
            bindOptionalText(stmt, index: 3, MessageLocator.parse(id).cacheFallbackID)
            bindText(stmt, index: 4, Self.removedFolder)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            let message = MailMessage(
                id: columnText(stmt, 0) ?? id,
                accountID: accountID,
                accountEmail: columnText(stmt, 1) ?? "",
                threadID: columnText(stmt, 2),
                from: columnText(stmt, 3) ?? "",
                to: decodeStringArray(columnText(stmt, 4)),
                cc: decodeStringArray(columnText(stmt, 5)),
                bcc: decodeStringArray(columnText(stmt, 6)),
                subject: columnText(stmt, 7) ?? "(no subject)",
                date: columnOptionalDate(stmt, 8),
                body: "",
                bodyHTML: nil,
                isUnread: sqlite3_column_int(stmt, 9) != 0,
                labels: decodeStringArray(columnText(stmt, 10)),
                attachments: [],
                mailbox: columnText(stmt, 11),
                mailboxKind: columnText(stmt, 12),
                rfcMessageID: columnText(stmt, 15)
            )
            return (message, columnText(stmt, 13) ?? "", columnText(stmt, 14) ?? "", sqlite3_column_int(stmt, 16) != 0, Int(sqlite3_column_int(stmt, 17)))
        }
        guard var found = row, let eml = (found.removed ? removedStore : emlStore).read(found.path) else { return nil }
        if found.level < EMLLevel.text.rawValue {
            found.message.body = "Only the headers of this message were stored before it was removed from the server."
            return found.message
        }
        let parsed = MIMEParser.parse(raw: eml)
        found.message.body = parsed.text
        found.message.bodyHTML = parsed.html
        found.message.attachments = attachmentMetas(accountID: accountID, contentKey: found.key)
        return found.message
    }

    func attachmentMetas(accountID: UUID, contentKey: String) -> [MailAttachmentMeta] {
        read([]) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT part_id, filename, mime_type, size FROM attachments WHERE account_id = ?1 AND content_key = ?2 ORDER BY rowid;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, contentKey)
            var metas: [MailAttachmentMeta] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                metas.append(MailAttachmentMeta(
                    id: columnText(stmt, 0) ?? "",
                    filename: columnText(stmt, 1) ?? "attachment",
                    mimeType: columnText(stmt, 2) ?? "application/octet-stream",
                    size: Int(sqlite3_column_int64(stmt, 3))
                ))
            }
            return metas
        }
    }

    // MARK: - Tags

    /// A message's conversation: a reply's thread id can name a message mid-conversation, whose own thread id wins.
    private static let canonicalThreadSQL = """
    COALESCE((SELECT r.thread_id FROM messages r
              WHERE r.account_id = m.account_id AND r.rfc_message_id = m.thread_id AND r.thread_id IS NOT NULL
              LIMIT 1), m.thread_id, m.message_id)
    """

    /// Tag names on each listed message, from its own tags and its conversation's, sorted.
    func tagsByMessage(accountID: UUID, ids: [String]) -> [String: [String]] {
        guard !ids.isEmpty else { return [:] }
        return read([:]) { db in
            guard scalarInt("SELECT EXISTS (SELECT 1 FROM tagdb.message_tags) OR EXISTS (SELECT 1 FROM tagdb.thread_tags);", [], on: db) > 0 else {
                return [:]
            }
            var found: [String: Set<String>] = [:]
            let unique = Array(Set(ids))
            for start in stride(from: 0, to: unique.count, by: 400) {
                let slice = Array(unique[start..<min(start + 400, unique.count)])
                let marks = slice.map { _ in "?" }.joined(separator: ", ")
                let sql = """
                SELECT m.message_id, t.name FROM messages m
                JOIN tagdb.message_tags mt ON mt.account_id = m.account_id AND mt.content_key = m.content_key
                JOIN tagdb.tags t ON t.key = mt.tag_key
                WHERE m.account_id = ? AND m.message_id IN (\(marks))
                UNION
                SELECT m.message_id, t.name FROM messages m
                JOIN tagdb.thread_tags tt ON tt.account_id = m.account_id
                JOIN tagdb.tags t ON t.key = tt.tag_key
                WHERE m.account_id = ? AND m.message_id IN (\(marks)) AND tt.thread_key = \(Self.canonicalThreadSQL);
                """
                let account = SQLBindValue.text(accountID.uuidString)
                let idValues = slice.map { SQLBindValue.text($0) }
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    sqlite3_finalize(stmt)
                    return [:]
                }
                bind([account] + idValues + [account] + idValues, to: stmt)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let id = columnText(stmt, 0), let name = columnText(stmt, 1) {
                        found[id, default: []].insert(name)
                    }
                }
                sqlite3_finalize(stmt)
            }
            return found.mapValues { $0.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending } }
        }
    }

    /// Fills in `tags` on each summary (nil stays for untagged messages, so results don't grow).
    func attachTags(_ summaries: [MailSummary]) -> [MailSummary] {
        var result = summaries
        let byAccount = Dictionary(grouping: summaries.indices, by: { summaries[$0].accountID })
        for (accountID, indices) in byAccount {
            let tags = tagsByMessage(accountID: accountID, ids: indices.map { summaries[$0].id })
            guard !tags.isEmpty else { continue }
            for index in indices {
                result[index].tags = tags[summaries[index].id]
            }
        }
        return result
    }

    /// Tags or untags messages (every stored copy) and conversations (later replies included). Removing a tag from
    /// a message also removes it from the message's conversation, since the conversation's tag would still show.
    @discardableResult
    func applyTags(
        accountID: UUID,
        messageIDs: [String],
        threadIDs: [String],
        add: [String],
        remove: [String],
        color: TagColor? = nil,
        source: String
    ) -> TagChange {
        let account = accountID.uuidString
        let now = Date().timeIntervalSince1970
        let change: TagChange = write(TagChange()) { db in
            var change = TagChange()
            var contentKeys: [String] = []
            var messageThreads: [String] = []
            for id in messageIDs {
                let sql = """
                SELECT m.content_key, \(Self.canonicalThreadSQL) FROM messages m
                WHERE m.account_id = ?1 AND (m.message_id = ?2 OR m.native_id = ?3) LIMIT 1;
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
                bindText(stmt, index: 1, account)
                bindText(stmt, index: 2, id)
                bindOptionalText(stmt, index: 3, MessageLocator.parse(id).cacheFallbackID)
                if sqlite3_step(stmt) == SQLITE_ROW, let key = columnText(stmt, 0) {
                    if !contentKeys.contains(key) { contentKeys.append(key) }
                    if let thread = columnText(stmt, 1), !messageThreads.contains(thread) { messageThreads.append(thread) }
                } else {
                    change.notFound.append(id)
                }
                sqlite3_finalize(stmt)
            }
            var threadKeys: [String] = []
            for id in threadIDs {
                let sql = """
                SELECT \(Self.canonicalThreadSQL) FROM messages m
                WHERE m.account_id = ?1 AND (m.thread_id = ?2 OR m.message_id = ?2 OR m.rfc_message_id = ?2 OR m.native_id = ?3)
                LIMIT 1;
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
                bindText(stmt, index: 1, account)
                bindText(stmt, index: 2, id)
                bindOptionalText(stmt, index: 3, MessageLocator.parse(id).cacheFallbackID)
                if sqlite3_step(stmt) == SQLITE_ROW, let key = columnText(stmt, 0) {
                    if !threadKeys.contains(key) { threadKeys.append(key) }
                } else {
                    change.notFound.append(id)
                }
                sqlite3_finalize(stmt)
            }

            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for name in add {
                let key = TagName.key(name)
                run(
                    """
                    INSERT INTO tagdb.tags (key, name, color, created_at) VALUES (?1, ?2, ?3, ?4)
                    ON CONFLICT(key) DO UPDATE SET color = COALESCE(excluded.color, color);
                    """,
                    [.text(key), .text(name), color.map { .text($0.rawValue) } ?? .null, .double(now)],
                    on: db
                )
                for contentKey in contentKeys {
                    run(
                        "INSERT OR IGNORE INTO tagdb.message_tags (account_id, content_key, tag_key, source, created_at) VALUES (?1, ?2, ?3, ?4, ?5);",
                        [.text(account), .text(contentKey), .text(key), .text(source), .double(now)],
                        on: db
                    )
                }
                for thread in threadKeys {
                    run(
                        "INSERT OR IGNORE INTO tagdb.thread_tags (account_id, thread_key, tag_key, source, created_at) VALUES (?1, ?2, ?3, ?4, ?5);",
                        [.text(account), .text(thread), .text(key), .text(source), .double(now)],
                        on: db
                    )
                }
            }
            for name in remove {
                let key = TagName.key(name)
                var keys = contentKeys
                for thread in threadKeys {
                    keys += threadContentKeysLocked(account: account, threadKey: thread, on: db)
                }
                for contentKey in Set(keys) {
                    run("DELETE FROM tagdb.message_tags WHERE account_id = ?1 AND content_key = ?2 AND tag_key = ?3;", [.text(account), .text(contentKey), .text(key)], on: db)
                }
                for thread in Set(threadKeys + messageThreads) {
                    run("DELETE FROM tagdb.thread_tags WHERE account_id = ?1 AND thread_key = ?2 AND tag_key = ?3;", [.text(account), .text(thread), .text(key)], on: db)
                }
            }
            exec("COMMIT;", on: db)
            change.messages = contentKeys.count
            change.conversations = threadKeys.count
            return change
        }
        notifyChange()
        return change
    }

    private func threadContentKeysLocked(account: String, threadKey: String, on db: OpaquePointer) -> [String] {
        let sql = """
        SELECT DISTINCT m.content_key FROM messages m
        WHERE m.account_id = ?1 AND (m.thread_id = ?2 OR m.message_id = ?2 OR m.thread_id IN (
            SELECT p.rfc_message_id FROM messages p
            WHERE p.account_id = ?1 AND p.thread_id = ?2 AND p.rfc_message_id IS NOT NULL));
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, account)
        bindText(stmt, index: 2, threadKey)
        var keys: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let key = columnText(stmt, 0) { keys.append(key) }
        }
        return keys
    }

    /// Every tag, with counts for one account (or all). Tags of messages no longer stored are kept but not counted.
    func tagList(accountID: UUID? = nil) -> [TagSummary] {
        read([]) { db in
            let accountFilter = accountID == nil ? "" : " AND mt.account_id = ?1"
            let threadFilter = accountID == nil ? "" : " AND tt.account_id = ?1"
            let sql = """
            SELECT t.name, t.color,
                (SELECT COUNT(*) FROM tagdb.message_tags mt
                 WHERE mt.tag_key = t.key\(accountFilter)
                   AND EXISTS (SELECT 1 FROM messages m WHERE m.account_id = mt.account_id AND m.content_key = mt.content_key)),
                (SELECT COUNT(*) FROM tagdb.thread_tags tt WHERE tt.tag_key = t.key\(threadFilter))
            FROM tagdb.tags t
            ORDER BY t.key;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            if let accountID { bindText(stmt, index: 1, accountID.uuidString) }
            var tags: [TagSummary] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                tags.append(TagSummary(
                    name: columnText(stmt, 0) ?? "",
                    color: columnText(stmt, 1).flatMap(TagColor.init(rawValue:)),
                    messages: Int(sqlite3_column_int64(stmt, 2)),
                    conversations: Int(sqlite3_column_int64(stmt, 3))
                ))
            }
            return tags
        }
    }

    /// Accounts with stored mail or a conversation carrying the tag or one nested under it.
    func accountsWithTag(_ name: String) -> Set<UUID> {
        let key = TagName.key(name)
        let nested = key.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_") + "/%"
        return read([]) { db in
            let sql = """
            SELECT mt.account_id FROM tagdb.message_tags mt
            WHERE (mt.tag_key = ?1 OR mt.tag_key LIKE ?2 ESCAPE '\\')
              AND EXISTS (SELECT 1 FROM messages m WHERE m.account_id = mt.account_id AND m.content_key = mt.content_key)
            UNION
            SELECT tt.account_id FROM tagdb.thread_tags tt WHERE tt.tag_key = ?1 OR tt.tag_key LIKE ?2 ESCAPE '\\';
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, key)
            bindText(stmt, index: 2, nested)
            var accounts = Set<UUID>()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let id = columnText(stmt, 0).flatMap(UUID.init(uuidString:)) { accounts.insert(id) }
            }
            return accounts
        }
    }

    /// Creates the tag if needed and sets its color (nil clears it).
    func setTagColor(_ name: String, color: TagColor?) {
        write(()) { db in
            run(
                """
                INSERT INTO tagdb.tags (key, name, color, created_at) VALUES (?1, ?2, ?3, ?4)
                ON CONFLICT(key) DO UPDATE SET color = excluded.color;
                """,
                [.text(TagName.key(name)), .text(name), color.map { .text($0.rawValue) } ?? .null, .double(Date().timeIntervalSince1970)],
                on: db
            )
        }
        notifyChange()
    }

    /// Renames a tag and the tags nested under it, merging into a tag that already has the new name.
    func renameTag(_ old: String, to newName: String) {
        let oldKey = TagName.key(old)
        let newKey = TagName.key(newName)
        write(()) { db in
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            if oldKey == newKey {
                run("UPDATE tagdb.tags SET name = ?2 WHERE key = ?1;", [.text(oldKey), .text(newName)], on: db)
            } else {
                var rows: [(key: String, name: String, color: String?)] = []
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT key, name, color FROM tagdb.tags WHERE key = ?1 OR substr(key, 1, length(?1) + 1) = ?1 || '/';", -1, &stmt, nil) == SQLITE_OK, let stmt {
                    bindText(stmt, index: 1, oldKey)
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        rows.append((columnText(stmt, 0) ?? "", columnText(stmt, 1) ?? "", columnText(stmt, 2)))
                    }
                    sqlite3_finalize(stmt)
                }
                for row in rows {
                    let suffix = String(row.name.dropFirst(min(row.name.count, TagName.clean(old)?.count ?? row.name.count)))
                    let name = newName + suffix
                    let key = TagName.key(name)
                    run(
                        "INSERT OR IGNORE INTO tagdb.tags (key, name, color, created_at) VALUES (?1, ?2, ?3, ?4);",
                        [.text(key), .text(name), row.color.map { .text($0) } ?? .null, .double(Date().timeIntervalSince1970)],
                        on: db
                    )
                    for table in ["message_tags", "thread_tags"] {
                        run("UPDATE OR IGNORE tagdb.\(table) SET tag_key = ?2 WHERE tag_key = ?1;", [.text(row.key), .text(key)], on: db)
                        run("DELETE FROM tagdb.\(table) WHERE tag_key = ?1;", [.text(row.key)], on: db)
                    }
                    run("DELETE FROM tagdb.tags WHERE key = ?1;", [.text(row.key)], on: db)
                }
            }
            exec("COMMIT;", on: db)
        }
        notifyChange()
    }

    /// Deletes one tag everywhere; tags nested under it stay.
    func deleteTag(_ name: String) {
        let key = TagName.key(name)
        write(()) { db in
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for table in ["message_tags", "thread_tags"] {
                run("DELETE FROM tagdb.\(table) WHERE tag_key = ?1;", [.text(key)], on: db)
            }
            run("DELETE FROM tagdb.tags WHERE key = ?1;", [.text(key)], on: db)
            exec("COMMIT;", on: db)
        }
        notifyChange()
    }

    /// Exports local tags and tag assignments scoped to `accountIDs` for encrypted cross-device state sync.
    func exportSyncedTags(accountIDs: [UUID], deviceID: String) -> (
        tags: [String: SyncedTagDefinition],
        messageTags: [String: SyncedMessageTag],
        threadTags: [String: SyncedThreadTag]
    ) {
        let allowedAccounts = Set(accountIDs.map(\.uuidString))
        return read(([:], [:], [:])) { db in
            var tags: [String: SyncedTagDefinition] = [:]
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT key, name, color, created_at FROM tagdb.tags;", -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let key = columnText(stmt, 0) ?? ""
                    let name = columnText(stmt, 1) ?? ""
                    let color = columnText(stmt, 2)
                    let created = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                    tags[key] = SyncedTagDefinition(key: key, name: name, color: color, updatedAt: created, deleted: false, deviceID: deviceID)
                }
            }

            var messageTags: [String: SyncedMessageTag] = [:]
            var mStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT account_id, content_key, tag_key, source, created_at FROM tagdb.message_tags;", -1, &mStmt, nil) == SQLITE_OK, let mStmt {
                defer { sqlite3_finalize(mStmt) }
                while sqlite3_step(mStmt) == SQLITE_ROW {
                    let acc = columnText(mStmt, 0) ?? ""
                    guard allowedAccounts.isEmpty || allowedAccounts.contains(acc) else { continue }
                    let rec = SyncedMessageTag(
                        accountID: acc,
                        contentKey: columnText(mStmt, 1) ?? "",
                        tagKey: columnText(mStmt, 2) ?? "",
                        source: columnText(mStmt, 3) ?? "user",
                        updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(mStmt, 4)),
                        deleted: false,
                        deviceID: deviceID
                    )
                    messageTags[rec.compositeKey] = rec
                }
            }

            var threadTags: [String: SyncedThreadTag] = [:]
            var tStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT account_id, thread_key, tag_key, source, created_at FROM tagdb.thread_tags;", -1, &tStmt, nil) == SQLITE_OK, let tStmt {
                defer { sqlite3_finalize(tStmt) }
                while sqlite3_step(tStmt) == SQLITE_ROW {
                    let acc = columnText(tStmt, 0) ?? ""
                    guard allowedAccounts.isEmpty || allowedAccounts.contains(acc) else { continue }
                    let rec = SyncedThreadTag(
                        accountID: acc,
                        threadKey: columnText(tStmt, 1) ?? "",
                        tagKey: columnText(tStmt, 2) ?? "",
                        source: columnText(tStmt, 3) ?? "user",
                        updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(tStmt, 4)),
                        deleted: false,
                        deviceID: deviceID
                    )
                    threadTags[rec.compositeKey] = rec
                }
            }
            return (tags, messageTags, threadTags)
        }
    }

    /// Applies merged cross-device tag definitions and assignments into `tagdb`.
    func applySyncedTags(
        tags: [String: SyncedTagDefinition],
        messageTags: [String: SyncedMessageTag],
        threadTags: [String: SyncedThreadTag],
        accountIDs: [UUID]
    ) {
        guard !tags.isEmpty || !messageTags.isEmpty || !threadTags.isEmpty else { return }
        let allowedAccounts = Set(accountIDs.map(\.uuidString))
        var changed = false
        write(()) { db in
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for tag in tags.values {
                if tag.deleted {
                    run("DELETE FROM tagdb.tags WHERE key = ?1;", [.text(tag.key)], on: db)
                    if sqlite3_changes(db) > 0 { changed = true }
                } else {
                    let colorParam: SQLBindValue = tag.color.map { .text($0) } ?? .null
                    run(
                        """
                        INSERT INTO tagdb.tags (key, name, color, created_at) VALUES (?1, ?2, ?3, ?4)
                        ON CONFLICT(key) DO UPDATE SET name = excluded.name, color = COALESCE(excluded.color, tagdb.tags.color);
                        """,
                        [.text(tag.key), .text(tag.name), colorParam, .double(tag.updatedAt.timeIntervalSince1970)],
                        on: db
                    )
                    if sqlite3_changes(db) > 0 { changed = true }
                }
            }
            for mt in messageTags.values where allowedAccounts.isEmpty || allowedAccounts.contains(mt.accountID) {
                if mt.deleted {
                    run(
                        "DELETE FROM tagdb.message_tags WHERE account_id = ?1 AND content_key = ?2 AND tag_key = ?3;",
                        [.text(mt.accountID), .text(mt.contentKey), .text(mt.tagKey)],
                        on: db
                    )
                } else {
                    run(
                        "INSERT OR IGNORE INTO tagdb.message_tags (account_id, content_key, tag_key, source, created_at) VALUES (?1, ?2, ?3, ?4, ?5);",
                        [.text(mt.accountID), .text(mt.contentKey), .text(mt.tagKey), .text(mt.source), .double(mt.updatedAt.timeIntervalSince1970)],
                        on: db
                    )
                }
                if sqlite3_changes(db) > 0 { changed = true }
            }
            for tt in threadTags.values where allowedAccounts.isEmpty || allowedAccounts.contains(tt.accountID) {
                if tt.deleted {
                    run(
                        "DELETE FROM tagdb.thread_tags WHERE account_id = ?1 AND thread_key = ?2 AND tag_key = ?3;",
                        [.text(tt.accountID), .text(tt.threadKey), .text(tt.tagKey)],
                        on: db
                    )
                } else {
                    run(
                        "INSERT OR IGNORE INTO tagdb.thread_tags (account_id, thread_key, tag_key, source, created_at) VALUES (?1, ?2, ?3, ?4, ?5);",
                        [.text(tt.accountID), .text(tt.threadKey), .text(tt.tagKey), .text(tt.source), .double(tt.updatedAt.timeIntervalSince1970)],
                        on: db
                    )
                }
                if sqlite3_changes(db) > 0 { changed = true }
            }
            exec("COMMIT;", on: db)
        }
        if changed {
            notifyChange()
        }
    }

    // MARK: - Local Search

    func search(
        accountID: UUID,
        mailboxes: [String]?,
        query: String,
        after: Date?,
        before: Date?,
        limit: Int
    ) -> [MailSummary] {
        let parsed = MailQuery.lenient(query)
        return read([]) { db in
            for useFTS in Self.ftsAttempts(parsed) {
                let filter = searchFilter(accountID: accountID, mailboxes: mailboxes, parsed: parsed, after: after, before: before, useFTS: useFTS)
                let sql = """
                SELECT m.message_id, m.account_email, m.thread_id, m.from_addr, m.to_json,
                       m.subject, m.date_ts, m.snippet, m.is_unread, m.labels_json,
                       m.mailbox, m.mailbox_kind, m.rfc_message_id
                FROM messages m
                \(filter.join)
                WHERE \(filter.clauses.joined(separator: " AND "))
                ORDER BY COALESCE(m.date_ts, 0) DESC
                LIMIT \(max(limit, 1));
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    sqlite3_finalize(stmt)
                    continue
                }
                defer { sqlite3_finalize(stmt) }
                bind(filter.bindings, to: stmt)
                return collectSummariesLocked(stmt: stmt, accountID: accountID)
            }
            return []
        }
    }

    /// Returns the subset of `ids` that have at least one stored attachment record in the cache.
    func messageIDsWithAttachments(accountID: UUID, ids: [String]) -> Set<String> {
        let unique = Array(Set(ids))
        guard !unique.isEmpty else { return [] }
        return read([]) { db in
            let placeholders = Array(repeating: "?", count: unique.count).joined(separator: ",")
            let sql = """
            SELECT DISTINCT m.message_id
            FROM messages m
            WHERE m.account_id = ?
              AND m.message_id IN (\(placeholders))
              AND EXISTS (
                  SELECT 1 FROM attachments a
                  WHERE a.account_id = m.account_id AND a.content_key = m.content_key
              );
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            var bindings: [SQLBindValue] = [.text(accountID.uuidString)]
            bindings.append(contentsOf: unique.map { .text($0) })
            bind(bindings, to: stmt)
            var found = Set<String>()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let id = columnText(stmt, 0) {
                    found.insert(id)
                }
            }
            return found
        }
    }

    /// Fast deduplicated match count for one account (used for live hit badges in Global Search).
    func searchCount(
        accountID: UUID,
        mailboxes: [String]?,
        query parsed: MailQuery,
        after: Date?,
        before: Date?
    ) -> Int {
        read(0) { db in
            for useFTS in Self.ftsAttempts(parsed) {
                let filter = searchFilter(accountID: accountID, mailboxes: mailboxes, parsed: parsed, after: after, before: before, useFTS: useFTS)
                let sql = "SELECT COUNT(DISTINCT \(Self.copyKeySQL)) FROM messages m \(filter.join) WHERE \(filter.clauses.joined(separator: " AND "));"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    sqlite3_finalize(stmt)
                    continue
                }
                bind(filter.bindings, to: stmt)
                let status = sqlite3_step(stmt)
                let count = status == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
                sqlite3_finalize(stmt)
                if status != SQLITE_ROW && status != SQLITE_DONE, useFTS { continue }
                return count
            }
            return 0
        }
    }

    /// One page of local results, newest first, starting after `position`. A message filed in several folders
    /// (Gmail labels over IMAP) appears once, preferring a copy outside All Mail, Trash and Spam.
    func searchPage(
        accountID: UUID,
        mailboxes: [String]?,
        query parsed: MailQuery,
        after: Date?,
        before: Date?,
        startingAfter position: LocalPagePosition?,
        limit: Int,
        includeTotal: Bool = true
    ) -> LocalSearchPage {
        read(LocalSearchPage()) { db in
            let pageLimit = max(limit, 1)
            for useFTS in Self.ftsAttempts(parsed) {
                let filter = searchFilter(accountID: accountID, mailboxes: mailboxes, parsed: parsed, after: after, before: before, useFTS: useFTS)
                var whereClauses = filter.clauses
                var bindings = filter.bindings
                var cursor = ""
                if let position {
                    // Since copyKey includes IFNULL(m.date_ts, 0), every copy in a group shares the exact same date_ts.
                    // Pre-filtering date_ts <= position.date prunes newer rows before GROUP BY while preserving ties.
                    whereClauses.append("COALESCE(m.date_ts, 0) <= ?")
                    bindings.append(.double(position.date))
                    cursor = "WHERE sort_date < ? OR (sort_date = ? AND win_rid < ?)"
                    bindings += [.double(position.date), .double(position.date), .int(Int(position.rowID))]
                }
                // Narrow late-row-lookup: deduplicate and sort only compact keys + rowids, then fetch wide columns
                // (`snippet`, `to_json`, `labels_json`, etc.) only for the final `pageLimit` rows.
                let sql = """
                WITH deduped AS (
                    SELECT (MIN(((\(Self.copyRankSQL)) << 48) | m.rowid) & 281474976710655) AS win_rid,
                           MAX(COALESCE(m.date_ts, 0)) AS sort_date
                    FROM messages m
                    \(filter.join)
                    WHERE \(whereClauses.joined(separator: " AND "))
                    GROUP BY \(Self.copyKeySQL)
                ),
                page_ids AS (
                    SELECT win_rid, sort_date
                    FROM deduped
                    \(cursor)
                    ORDER BY sort_date DESC, win_rid DESC
                    LIMIT \(pageLimit)
                )
                SELECT m.message_id, m.account_email, m.thread_id, m.from_addr, m.to_json, m.subject, m.date_ts, m.snippet,
                       m.is_unread, m.labels_json, m.mailbox, m.mailbox_kind, m.rfc_message_id, m.rowid
                FROM page_ids p
                JOIN messages m ON m.rowid = p.win_rid
                ORDER BY p.sort_date DESC, p.win_rid DESC;
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    sqlite3_finalize(stmt)
                    continue
                }
                bind(bindings, to: stmt)
                var page = LocalSearchPage()
                var status = sqlite3_step(stmt)
                while status == SQLITE_ROW {
                    page.hits.append(LocalSearchHit(
                        summary: summaryLocked(stmt, accountID: accountID),
                        position: LocalPagePosition(date: sqlite3_column_double(stmt, 6), rowID: sqlite3_column_int64(stmt, 13))
                    ))
                    status = sqlite3_step(stmt)
                }
                sqlite3_finalize(stmt)
                // FTS reports a query it can't parse when stepping, not when preparing.
                if status != SQLITE_DONE, useFTS { continue }
                if !includeTotal {
                    page.total = page.hits.count
                } else if position == nil && page.hits.count < pageLimit {
                    page.total = page.hits.count
                } else {
                    page.total = scalarInt(
                        "SELECT COUNT(DISTINCT \(Self.copyKeySQL)) FROM messages m \(filter.join) WHERE \(filter.clauses.joined(separator: " AND "));",
                        filter.bindings,
                        on: db
                    )
                }
                return page
            }
            return LocalSearchPage()
        }
    }

    /// One page of conversations with a matching message, newest first, starting after `position`. Each thread
    /// is keyed by its canonical thread id (a reply's thread id can name a message mid-conversation).
    func threadPage(
        accountID: UUID,
        mailboxes: [String]?,
        query parsed: MailQuery,
        after: Date?,
        before: Date?,
        startingAfter position: LocalThreadPosition?,
        limit: Int
    ) -> LocalThreadPage {
        read(LocalThreadPage()) { db in
            let pageLimit = max(limit, 1)
            for useFTS in Self.ftsAttempts(parsed) {
                let filter = searchFilter(accountID: accountID, mailboxes: mailboxes, parsed: parsed, after: after, before: before, useFTS: useFTS)
                var bindings = filter.bindings
                var cursor = ""
                if let position {
                    cursor = "WHERE last_date < ? OR (last_date = ? AND thread_key < ?)"
                    bindings += [.double(position.date), .double(position.date), .text(position.key)]
                }
                // Narrow late-row-lookup: group and sort compact thread metadata first, then join `messages`
                // only for the final `pageLimit` winning rowids.
                let sql = """
                WITH hits AS (
                    SELECT m.rowid AS rid,
                           COALESCE(m.date_ts, 0) AS date_ts,
                           m.is_unread,
                           COALESCE(
                               (SELECT r.thread_id FROM messages r
                                WHERE r.account_id = m.account_id AND r.rfc_message_id = m.thread_id AND r.thread_id IS NOT NULL
                                LIMIT 1),
                               m.thread_id, m.message_id
                           ) AS thread_key,
                           \(Self.copyKeySQL) AS copy_key
                    FROM messages m
                    \(filter.join)
                    WHERE \(filter.clauses.joined(separator: " AND "))
                ),
                threads AS (
                    SELECT rid, thread_key, MAX(date_ts) AS last_date,
                           COUNT(DISTINCT copy_key) AS matched,
                           SUM(is_unread) > 0 AS has_unread
                    FROM hits
                    GROUP BY thread_key
                ),
                page_threads AS (
                    SELECT rid, thread_key, last_date, matched, has_unread
                    FROM threads
                    \(cursor)
                    ORDER BY last_date DESC, thread_key DESC
                    LIMIT \(pageLimit)
                )
                SELECT m.message_id, m.account_email, p.thread_key, m.from_addr, m.to_json, m.subject, NULLIF(p.last_date, 0), m.snippet,
                       p.has_unread, m.labels_json, m.mailbox, m.mailbox_kind, m.rfc_message_id, p.matched
                FROM page_threads p
                JOIN messages m ON m.rowid = p.rid
                ORDER BY p.last_date DESC, p.thread_key DESC;
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    sqlite3_finalize(stmt)
                    continue
                }
                bind(bindings, to: stmt)
                var page = LocalThreadPage()
                var status = sqlite3_step(stmt)
                while status == SQLITE_ROW {
                    let newest = summaryLocked(stmt, accountID: accountID)
                    page.threads.append(LocalThreadHit(
                        key: newest.threadID ?? newest.id,
                        newest: newest,
                        matched: Int(sqlite3_column_int64(stmt, 13)),
                        hasUnread: newest.isUnread,
                        lastDate: newest.date?.timeIntervalSince1970 ?? 0
                    ))
                    status = sqlite3_step(stmt)
                }
                sqlite3_finalize(stmt)
                if status != SQLITE_DONE, useFTS { continue }
                if position == nil && page.threads.count < pageLimit {
                    page.total = page.threads.count
                } else {
                    page.total = scalarInt(
                        """
                        SELECT COUNT(DISTINCT COALESCE(
                            (SELECT r.thread_id FROM messages r
                             WHERE r.account_id = m.account_id AND r.rfc_message_id = m.thread_id AND r.thread_id IS NOT NULL
                             LIMIT 1),
                            m.thread_id, m.message_id))
                        FROM messages m \(filter.join) WHERE \(filter.clauses.joined(separator: " AND "));
                        """,
                        filter.bindings,
                        on: db
                    )
                }
                return page
            }
            return LocalThreadPage()
        }
    }

    /// The canonical thread of a cached message, or nil when the id isn't cached.
    func threadKey(accountID: UUID, messageID: String) -> String? {
        read(nil) { db in
            let sql = """
            SELECT COALESCE(
                (SELECT r.thread_id FROM messages r
                 WHERE r.account_id = m.account_id AND r.rfc_message_id = m.thread_id AND r.thread_id IS NOT NULL
                 LIMIT 1),
                m.thread_id, m.message_id)
            FROM messages m
            WHERE m.account_id = ?1 AND (m.message_id = ?2 OR m.native_id = ?3)
            LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, messageID)
            bindOptionalText(stmt, index: 3, MessageLocator.parse(messageID).cacheFallbackID)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return columnText(stmt, 0)
        }
    }

    /// One cached listing row by id.
    func summary(accountID: UUID, id: String) -> MailSummary? {
        read(nil) { db in
            let sql = """
            SELECT m.message_id, m.account_email, m.thread_id, m.from_addr, m.to_json,
                   m.subject, m.date_ts, m.snippet, m.is_unread, m.labels_json,
                   m.mailbox, m.mailbox_kind, m.rfc_message_id
            FROM messages m
            WHERE m.account_id = ?1 AND (m.message_id = ?2 OR m.native_id = ?3)
            LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, id)
            bindOptionalText(stmt, index: 3, MessageLocator.parse(id).cacheFallbackID)
            return collectSummariesLocked(stmt: stmt, accountID: accountID).first
        }
    }

    /// Copies of one message in several folders share sender, date and subject (as `MailThread.copyKey`).
    private static let copyKeySQL = "m.from_addr || '|' || IFNULL(m.date_ts, 0) || '|' || m.subject"
    /// Which copy of a message to show: one outside All Mail, Trash and Spam first.
    private static let copyRankSQL = "CASE WHEN LOWER(IFNULL(m.mailbox_kind, '')) IN ('all', 'trash', 'spam') THEN 1 ELSE 0 END"

    /// FTS first when the text has searchable terms, then LIKE in case FTS rejects them.
    private static func ftsAttempts(_ parsed: MailQuery) -> [Bool] {
        parsed.hasText ? [true, false] : [false]
    }

    /// A query word as an FTS phrase, or nil when it has nothing the index keeps (letters or digits).
    static func ftsPhrase(_ word: String) -> String? {
        let safe = SearchSegmenter.segmented(word.replacingOccurrences(of: "\"", with: " "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard safe.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return "\"\(safe)\""
    }

    private func searchFilter(
        accountID: UUID,
        mailboxes: [String]?,
        parsed: MailQuery,
        after: Date?,
        before: Date?,
        useFTS: Bool
    ) -> (join: String, clauses: [String], bindings: [SQLBindValue]) {
        var clauses: [String] = ["m.account_id = ?"]
        var bindings: [SQLBindValue] = [.text(accountID.uuidString)]

        if let mailboxes, !mailboxes.isEmpty {
            let nonAnywhere = mailboxes.filter { $0.lowercased() != "anywhere" && $0.lowercased() != "everywhere" }
            if !nonAnywhere.isEmpty {
                // Rows in a folder whose name has a known kind (Inbox, Spam, All Mail…) carry that kind, so those are
                // matched by kind alone, which the (account, kind, date) index serves; other folders need the name.
                var kinds: [String] = []
                var names: [String] = []
                for box in nonAnywhere {
                    let kind = MailboxMatcher.kind(ofName: box).rawValue
                    if kind != MailboxKind.other.rawValue {
                        if !kinds.contains(kind) { kinds.append(kind) }
                    } else {
                        names.append(box)
                    }
                }
                var subClauses: [String] = []
                if !kinds.isEmpty {
                    subClauses.append("m.mailbox_kind IN (" + kinds.map { _ in "?" }.joined(separator: ", ") + ")")
                    bindings.append(contentsOf: kinds.map { .text($0) })
                }
                for name in names {
                    subClauses.append("LOWER(m.mailbox) = LOWER(?)")
                    bindings.append(.text(name))
                }
                clauses.append("(" + subClauses.joined(separator: " OR ") + ")")
            }
        }

        if let after {
            clauses.append("m.date_ts >= ?")
            bindings.append(.double(after.timeIntervalSince1970))
        }
        if let before {
            clauses.append("m.date_ts < ?")
            bindings.append(.double(before.timeIntervalSince1970))
        }

        // Clauses of plain words go into one MATCH over the joined index; words mixed with operators (or only
        // excluded words) are matched one by one.
        var join = ""
        var combined = Set<Int>()
        if useFTS {
            var positive: [String] = []
            var excluded: [String] = []
            for (index, clause) in parsed.clauses.enumerated() {
                let phrases = clause.compactMap { term -> (phrase: String, negated: Bool)? in
                    guard case .text(let word) = term.atom, let phrase = Self.ftsPhrase(word) else { return nil }
                    return (phrase, term.negated)
                }
                guard phrases.count == clause.count else { continue }
                if phrases.allSatisfy({ !$0.negated }) {
                    positive.append(phrases.count == 1 ? phrases[0].phrase : "(" + phrases.map(\.phrase).joined(separator: " OR ") + ")")
                    combined.insert(index)
                } else if phrases.count == 1 {
                    excluded.append(phrases[0].phrase)
                    combined.insert(index)
                }
            }
            if positive.isEmpty {
                combined = []
            } else {
                join = "INNER JOIN messages_fts fts ON fts.rowid = m.rowid"
                clauses.append("messages_fts MATCH ?")
                bindings.append(.text(positive.joined(separator: " AND ") + excluded.map { " NOT \($0)" }.joined()))
            }
        }
        for (index, clause) in parsed.clauses.enumerated() where !combined.contains(index) {
            var alternatives: [String] = []
            for term in clause {
                guard let condition = condition(for: term.atom, useFTS: useFTS) else { continue }
                alternatives.append(term.negated ? "NOT (\(condition.sql))" : condition.sql)
                bindings.append(contentsOf: condition.bindings)
            }
            if !alternatives.isEmpty {
                clauses.append("(" + alternatives.joined(separator: " OR ") + ")")
            }
        }
        return (join, clauses, bindings)
    }

    /// SQL for one search term over `messages m`. Attachments, sizes and folder copies are found by content key,
    /// so they hold for every copy of a message.
    private func condition(for atom: MailQuery.Atom, useFTS: Bool) -> (sql: String, bindings: [SQLBindValue])? {
        func like(_ columns: [String], _ value: String) -> (sql: String, bindings: [SQLBindValue]) {
            (
                "(" + columns.map { "LOWER(\($0)) LIKE ?" }.joined(separator: " OR ") + ")",
                Array(repeating: .text("%\(value.lowercased())%"), count: columns.count)
            )
        }
        func address(_ columns: [String], _ value: String) -> (sql: String, bindings: [SQLBindValue]) {
            guard value.lowercased() == "me" else { return like(columns, value) }
            return ("(" + columns.map { "INSTR(LOWER(\($0)), LOWER(m.account_email)) > 0" }.joined(separator: " OR ") + ")", [])
        }
        let copies = "SELECT 1 FROM messages l WHERE l.account_id = m.account_id AND l.content_key = m.content_key"
        let parts = "SELECT 1 FROM attachments a WHERE a.account_id = m.account_id AND a.content_key = m.content_key"
        let stored = "SELECT 1 FROM contents c WHERE c.account_id = m.account_id AND c.content_key = m.content_key"
        switch atom {
        case .text(let word):
            if useFTS {
                guard let phrase = Self.ftsPhrase(word) else { return nil }
                return ("m.rowid IN (SELECT rowid FROM messages_fts WHERE messages_fts MATCH ?)", [.text(phrase)])
            }
            return like(["m.subject", "m.snippet", "m.from_addr", "m.to_json"], word)
        case .from(let value):
            return address(["m.from_addr"], value)
        case .to(let value):
            return address(["m.to_json", "m.cc_json", "m.bcc_json"], value)
        case .cc(let value):
            return address(["m.cc_json"], value)
        case .bcc(let value):
            return address(["m.bcc_json"], value)
        case .subject(let value):
            return like(["m.subject"], value)
        case .unread:
            return ("m.is_unread = 1", [])
        case .starred:
            return ("(INSTR(m.labels_json, ?) > 0 OR INSTR(m.labels_json, ?) > 0)", [.text(jsonElement("\\Flagged")), .text(jsonElement("STARRED"))])
        case .attachment:
            return ("EXISTS (\(parts))", [])
        case .filename(let value):
            return ("EXISTS (\(parts) AND LOWER(a.filename) LIKE ?)", [.text("%\(value.lowercased())%")])
        case .userLabels:
            return ("EXISTS (\(copies) AND l.mailbox_kind = ? AND l.mailbox != ?)", [.text(MailboxKind.other.rawValue), .text(Self.removedFolder)])
        case .label(let value):
            if let kind = MailQuery.labelKind(value) {
                return ("EXISTS (\(copies) AND l.mailbox_kind = ?)", [.text(kind.rawValue)])
            }
            let form = MailQuery.labelForm(value)
            let name = MailQuery.labelFormSQL("l.mailbox")
            return (
                "(EXISTS (\(copies) AND (\(name) = ? OR \(name) LIKE ?)) OR INSTR(LOWER(m.labels_json), ?) > 0)",
                [.text(form), .text("%-\(form)"), .text(jsonElement(value).lowercased())]
            )
        case .larger(let bytes):
            return ("EXISTS (\(stored) AND c.raw_size > ?)", [.int(Int(bytes))])
        case .smaller(let bytes):
            return ("EXISTS (\(stored) AND c.raw_size < ?)", [.int(Int(bytes))])
        case .after(let date):
            return ("m.date_ts >= ?", [.double(date.timeIntervalSince1970)])
        case .before(let date):
            return ("m.date_ts < ?", [.double(date.timeIntervalSince1970)])
        case .messageID(let value):
            let bare = value.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            return ("m.rfc_message_id IN (?, ?)", [.text("<\(bare)>"), .text(bare)])
        case .tag(let value):
            let key = TagName.key(value)
            let nested = key.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_") + "/%"
            let named = "(tag_key = ? OR tag_key LIKE ? ESCAPE '\\')"
            return (
                """
                (EXISTS (SELECT 1 FROM tagdb.message_tags WHERE account_id = m.account_id AND content_key = m.content_key AND \(named))
                 OR EXISTS (SELECT 1 FROM tagdb.thread_tags WHERE account_id = m.account_id AND \(named) AND thread_key = \(Self.canonicalThreadSQL)))
                """,
                [.text(key), .text(nested), .text(key), .text(nested)]
            )
        }
    }

    /// `value` as it appears inside a stored JSON array, quotes included.
    private func jsonElement(_ value: String) -> String {
        String(encodeStringArray([value]).dropFirst().dropLast())
    }

    func messageCount(accountID: UUID, mailbox: String = "INBOX", unreadOnly: Bool = false) -> Int? {
        read(nil) { db in
            let kind = MailboxMatcher.kind(ofName: mailbox).rawValue
            var sql = """
            SELECT COUNT(*) FROM messages
            WHERE account_id = ?1 AND (LOWER(mailbox) = LOWER(?2) OR LOWER(mailbox_kind) = LOWER(?3))
            """
            if unreadOnly {
                sql += " AND is_unread = 1"
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, mailbox)
            bindText(stmt, index: 3, kind)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return Int(sqlite3_column_int(stmt, 0))
        }
    }

    /// A thread's cached messages across folders, oldest first. Copies of one message in several folders (Gmail
    /// labels over IMAP) appear once, preferring the copy in `preferredMailbox`, then any folder but All Mail/Trash/Spam.
    func threadSummaries(accountID: UUID, threadID: String, preferredMailbox: String?, limit: Int = 200) -> [MailSummary] {
        let rows: [MailSummary] = read([]) { db in
            let sql = """
            SELECT m.message_id, m.account_email, m.thread_id, m.from_addr, m.to_json,
                   m.subject, m.date_ts, m.snippet, m.is_unread, m.labels_json,
                   m.mailbox, m.mailbox_kind, m.rfc_message_id
            FROM messages m
            WHERE m.account_id = ?1 AND m.thread_id = ?2
            ORDER BY COALESCE(m.date_ts, 0) ASC
            LIMIT \(max(limit, 1));
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, threadID)
            return collectSummariesLocked(stmt: stmt, accountID: accountID)
        }
        func rank(_ summary: MailSummary) -> Int {
            if let preferredMailbox, summary.mailbox?.caseInsensitiveCompare(preferredMailbox) == .orderedSame { return 0 }
            let kind = summary.mailboxKind.flatMap(MailboxKind.init(rawValue:)) ?? .other
            return [.all, .trash, .spam].contains(kind) ? 2 : 1
        }
        var best: [String: MailSummary] = [:]
        var order: [String] = []
        for row in rows {
            let key = MailThread.copyKey(row)
            if let current = best[key] {
                if rank(row) < rank(current) { best[key] = row }
            } else {
                best[key] = row
                order.append(key)
            }
        }
        return order.compactMap { best[$0] }
    }

    /// The cached thread of each message named by `keys` (Message-IDs), for thread ids that point mid-conversation.
    func canonicalThreadIDs(accountID: UUID, keys: Set<String>) -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        return read([:]) { db in
            let ids = Array(keys)
            let placeholders = (0..<ids.count).map { "?\($0 + 2)" }.joined(separator: ", ")
            let sql = """
            SELECT rfc_message_id, thread_id FROM messages
            WHERE account_id = ?1 AND rfc_message_id IN (\(placeholders)) AND thread_id IS NOT NULL;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            for (offset, id) in ids.enumerated() {
                bindText(stmt, index: Int32(offset + 2), id)
            }
            var map: [String: String] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let key = sqlite3_column_text(stmt, 0), let thread = sqlite3_column_text(stmt, 1) else { continue }
                map[String(cString: key)] = String(cString: thread)
            }
            return map
        }
    }

    /// Cached messages per thread id. Copies of one message in several folders (Gmail labels over IMAP) count once.
    func threadMessageCounts(accountID: UUID, threadIDs: Set<String>) -> [String: Int] {
        guard !threadIDs.isEmpty else { return [:] }
        return read([:]) { db in
            let ids = Array(threadIDs)
            let placeholders = (0..<ids.count).map { "?\($0 + 2)" }.joined(separator: ", ")
            let sql = """
            SELECT thread_id, COUNT(DISTINCT from_addr || '|' || IFNULL(date_ts, 0) || '|' || subject)
            FROM messages
            WHERE account_id = ?1 AND thread_id IN (\(placeholders))
            GROUP BY thread_id;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            for (offset, id) in ids.enumerated() {
                bindText(stmt, index: Int32(offset + 2), id)
            }
            var counts: [String: Int] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let raw = sqlite3_column_text(stmt, 0) else { continue }
                counts[String(cString: raw)] = Int(sqlite3_column_int(stmt, 1))
            }
            return counts
        }
    }

    /// Whether every requested folder has finished a complete mirror pass (or covers the requested dates).
    func canSatisfyFromCache(
        accountID: UUID,
        mailboxes: [String],
        query: String,
        after: Date?,
        before: Date? = nil
    ) -> Bool {
        if IMAPSearchQuery.looksLikeGmailRaw(query) {
            return false
        }
        let cached = cachedFolders(accountID: accountID)
        guard !cached.isEmpty else { return false }
        let targetBoxes = mailboxes.isEmpty ? ["INBOX"] : mailboxes
        for box in targetBoxes {
            if box.lowercased() == "anywhere" || box.lowercased() == "everywhere" {
                if !cached.contains(where: { $0.kind == MailboxKind.inbox.rawValue && $0.lastSyncedAt != nil }) {
                    return false
                }
                continue
            }
            let kind = MailboxMatcher.kind(ofName: box).rawValue
            guard let folder = cached.first(where: {
                $0.name.caseInsensitiveCompare(box) == .orderedSame
                    || ($0.kind == kind && kind != MailboxKind.other.rawValue)
            }), folder.lastSyncedAt != nil else {
                return false
            }
            if folder.isFullySynced { continue }
            if let after, let oldest = folder.oldestSyncedAt, after < oldest {
                return false
            }
            // Paging past the synced window (within a day, since server date filters are day-granular) needs the server.
            if let before, let oldest = folder.oldestSyncedAt, before <= oldest.addingTimeInterval(86_400) {
                return false
            }
        }
        return true
    }

    func recordLazyQuery(
        accountID: UUID,
        request: FolderSearchSpec,
        watermark: String?
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let key = Self.queryKey(for: request)
        let sql = """
        INSERT INTO cached_queries (account_id, query_key, limit_fetched, watermark, updated_at)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(account_id, query_key) DO UPDATE SET
            limit_fetched = MAX(cached_queries.limit_fetched, excluded.limit_fetched),
            watermark = COALESCE(excluded.watermark, cached_queries.watermark),
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, key)
            sqlite3_bind_int(stmt, 3, Int32(max(request.limit, 1)))
            bindOptionalText(stmt, index: 4, watermark)
            sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    func hasLazyQueryCached(accountID: UUID, request: FolderSearchSpec) -> Bool {
        read(false) { db in
            let key = Self.queryKey(for: request)
            let sql = """
            SELECT limit_fetched FROM cached_queries
            WHERE account_id = ?1 AND query_key = ?2
            LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, key)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
            let fetched = Int(sqlite3_column_int(stmt, 0))
            return fetched >= max(request.limit, 1)
        }
    }

    func invalidateLazyQueries(accountID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        exec("DELETE FROM cached_queries WHERE account_id = '\(accountID.uuidString)';", on: db)
    }

    private static func queryKey(for request: FolderSearchSpec) -> String {
        let boxes = (request.mailboxes.isEmpty ? ["INBOX"] : request.mailboxes)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .sorted()
            .joined(separator: ",")
        let q = request.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let afterStr = request.after.map { String(Int($0.timeIntervalSince1970)) } ?? ""
        let beforeStr = request.before.map { String(Int($0.timeIntervalSince1970)) } ?? ""
        return "boxes=\(boxes)|q=\(q)|after=\(afterStr)|before=\(beforeStr)"
    }

    // MARK: - Mutations & Invalidation

    func applyModify(accountID: UUID, id: String, action: MailModifyAction, label: String?) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let nativeID = MessageLocator.parse(id).cacheFallbackID
        switch action {
        case .markRead, .markUnread:
            let unread = action == .markUnread ? 1 : 0
            let sql = "UPDATE messages SET is_unread = ?1 WHERE account_id = ?2 AND (message_id = ?3 OR native_id = ?4);"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                sqlite3_bind_int(stmt, 1, Int32(unread))
                bindText(stmt, index: 2, accountID.uuidString)
                bindText(stmt, index: 3, id)
                bindOptionalText(stmt, index: 4, nativeID)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        case .trash where MessageLocator.parse(id).isIMAP, .archive where MessageLocator.parse(id).isIMAP:
            deleteMessageLocked(accountID: accountID, id: id, on: db)
        case .trash:
            let sql = "UPDATE messages SET mailbox = 'Trash', mailbox_kind = 'trash' WHERE account_id = ?1 AND (message_id = ?2 OR native_id = ?3);"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                bindText(stmt, index: 1, accountID.uuidString)
                bindText(stmt, index: 2, id)
                bindOptionalText(stmt, index: 3, nativeID)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        case .archive:
            let sql = "UPDATE messages SET mailbox = 'Archive', mailbox_kind = 'archive' WHERE account_id = ?1 AND (message_id = ?2 OR native_id = ?3);"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                bindText(stmt, index: 1, accountID.uuidString)
                bindText(stmt, index: 2, id)
                bindOptionalText(stmt, index: 3, nativeID)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        case .star:
            let flag = MessageLocator.parse(id).isIMAP ? "\\Flagged" : "STARRED"
            updateLabelsLocked(
                accountID: accountID,
                id: id,
                add: [flag],
                remove: [],
                folder: nil,
                on: db
            )
        case .unstar:
            updateLabelsLocked(
                accountID: accountID,
                id: id,
                add: [],
                remove: ["STARRED", "\\Flagged", "Flagged"],
                folder: nil,
                on: db
            )
        case .addLabel, .removeLabel:
            guard let label, !label.isEmpty else { return }
            updateLabelsLocked(
                accountID: accountID,
                id: id,
                add: action == .addLabel ? [label] : [],
                remove: action == .removeLabel ? [label] : [],
                folder: nil,
                on: db
            )
        }
    }

    func applyFileMessage(accountID: UUID, id: String, folder: String?, addLabels: [String], removeLabels: [String]) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        // An IMAP move gives the message a new UID in the destination; its next sync there lists it under the right id.
        if let folder, !folder.isEmpty, MessageLocator.parse(id).isIMAP {
            deleteMessageLocked(accountID: accountID, id: id, on: db)
            return
        }
        updateLabelsLocked(accountID: accountID, id: id, add: addLabels, remove: removeLabels, folder: folder, on: db)
    }

    func adjustFolderUnseen(accountID: UUID, folder: String, delta: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        let sql = """
        UPDATE folders SET unseen = MAX(unseen + ?1, 0)
        WHERE account_id = ?2 AND name = ?3 AND unseen IS NOT NULL;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(delta))
        bindText(stmt, index: 2, accountID.uuidString)
        bindText(stmt, index: 3, folder)
        _ = sqlite3_step(stmt)
    }

    /// Removes the listing row. Its content stays until the next mirror pass collects orphans, so a moved message
    /// that reappears in its new folder keeps its `.eml`.
    func deleteMessage(accountID: UUID, id: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        deleteMessageLocked(accountID: accountID, id: id, on: db)
    }

    private func deleteMessageLocked(accountID: UUID, id: String, on db: OpaquePointer) {
        exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
        deleteRowLocked(accountID: accountID, id: id, on: db)
        exec("COMMIT;", on: db)
    }

    private func deleteRowLocked(accountID: UUID, id: String, on db: OpaquePointer) {
        let nativeID = MessageLocator.parse(id).cacheFallbackID
        for sql in [
            "DELETE FROM messages_fts WHERE rowid IN (SELECT rowid FROM messages WHERE account_id = ?1 AND (message_id = ?2 OR native_id = ?3));",
            "DELETE FROM messages WHERE account_id = ?1 AND (message_id = ?2 OR native_id = ?3);"
        ] {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                bindText(stmt, index: 1, accountID.uuidString)
                bindText(stmt, index: 2, id)
                bindOptionalText(stmt, index: 3, nativeID)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    // MARK: - Storage

    /// Bytes of the index database files (database plus write-ahead log).
    func indexBytes() -> Int64 {
        var total: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            let path = databaseURL.path + suffix
            if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber {
                total += size.int64Value
            }
        }
        return total
    }

    /// Attachments of stored messages, largest first.
    func largestAttachments(accountID: UUID? = nil, limit: Int = 100) -> [CachedAttachmentRecord] {
        read([]) { db in
            let sql = """
            SELECT a.account_id, a.part_id, a.filename, a.mime_type, a.size, a.stored,
                   m.message_id, m.subject, m.from_addr, m.date_ts, c.removed_at IS NOT NULL
            FROM attachments a
            JOIN messages m ON m.account_id = a.account_id AND m.content_key = a.content_key
            LEFT JOIN contents c ON c.account_id = a.account_id AND c.content_key = a.content_key
            WHERE (?1 IS NULL OR a.account_id = ?1)
            GROUP BY a.account_id, a.content_key, a.part_id
            ORDER BY a.size DESC
            LIMIT ?2;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindOptionalText(stmt, index: 1, accountID?.uuidString)
            sqlite3_bind_int(stmt, 2, Int32(max(limit, 1)))
            var rows: [CachedAttachmentRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let account = columnText(stmt, 0).flatMap(UUID.init(uuidString:)) else { continue }
                rows.append(CachedAttachmentRecord(
                    accountID: account,
                    messageID: columnText(stmt, 6) ?? "",
                    partID: columnText(stmt, 1) ?? "",
                    filename: columnText(stmt, 2) ?? "attachment",
                    mimeType: columnText(stmt, 3) ?? "application/octet-stream",
                    size: sqlite3_column_int64(stmt, 4),
                    isStored: sqlite3_column_int(stmt, 5) != 0,
                    subject: columnText(stmt, 7) ?? "",
                    from: columnText(stmt, 8) ?? "",
                    date: columnOptionalDate(stmt, 9),
                    isRemoved: sqlite3_column_int(stmt, 10) != 0
                ))
            }
            return rows
        }
    }

    // MARK: - Contacts & Stats

    func frequentContacts(accountID: UUID, accountEmail: String, limit: Int) -> [MailContact] {
        read([]) { db in
            let sql = """
            SELECT to_json FROM messages
            WHERE account_id = ?1 AND (LOWER(mailbox_kind) = 'sent' OR LOWER(from_addr) LIKE ?2)
            ORDER BY COALESCE(date_ts, 0) DESC
            LIMIT 200;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, "%\(accountEmail.lowercased())%")

            var counts: [String: (name: String, count: Int)] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                let recipients = decodeStringArray(columnText(stmt, 0))
                for raw in recipients {
                    let lower = raw.lowercased()
                    if lower.contains(accountEmail.lowercased()) { continue }
                    let existing = counts[lower]
                    counts[lower] = (raw, (existing?.count ?? 0) + 1)
                }
            }
            return counts.map { MailContact(address: $0.key, name: $0.value.name, count: $0.value.count) }
                .sorted { $0.count > $1.count }
                .prefix(max(limit, 1))
                .map { $0 }
        }
    }

    /// Several accounts at once, sharing the whole-index counts.
    func accountStats(accountIDs: [UUID]) -> [UUID: AccountCacheStats] {
        let totalIndex = indexBytes()
        let allRows = read(0) { db in scalarInt("SELECT COUNT(*) FROM messages;", [], on: db) }
        var result: [UUID: AccountCacheStats] = [:]
        for id in accountIDs {
            result[id] = accountStats(accountID: id, totalIndex: totalIndex, allRows: allRows)
        }
        return result
    }

    func accountStats(accountID: UUID) -> AccountCacheStats {
        accountStats(accountID: accountID, totalIndex: indexBytes(), allRows: nil)
    }

    private func accountStats(accountID: UUID, totalIndex: Int64, allRows knownRows: Int?) -> AccountCacheStats {
        read(AccountCacheStats(accountID: accountID)) { db in
            let id = accountID.uuidString
            var result = AccountCacheStats(accountID: accountID)

            var msgStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT COUNT(*), MIN(date_ts), MAX(date_ts) FROM messages WHERE account_id = ?1;",
                -1,
                &msgStmt,
                nil
            ) == SQLITE_OK, let msgStmt {
                bindText(msgStmt, index: 1, id)
                if sqlite3_step(msgStmt) == SQLITE_ROW {
                    result.envelopeCount = Int(sqlite3_column_int(msgStmt, 0))
                    result.oldestMessageAt = columnOptionalDate(msgStmt, 1)
                    result.newestMessageAt = columnOptionalDate(msgStmt, 2)
                }
                sqlite3_finalize(msgStmt)
            }

            var contentStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                """
                SELECT COUNT(*), SUM(level >= 2), SUM(level = 3), COALESCE(SUM(eml_bytes), 0),
                       SUM(removed_at IS NOT NULL), COALESCE(SUM(CASE WHEN removed_at IS NOT NULL THEN eml_bytes ELSE 0 END), 0)
                FROM contents WHERE account_id = ?1;
                """,
                -1,
                &contentStmt,
                nil
            ) == SQLITE_OK, let contentStmt {
                bindText(contentStmt, index: 1, id)
                if sqlite3_step(contentStmt) == SQLITE_ROW {
                    result.contentCount = Int(sqlite3_column_int(contentStmt, 0))
                    result.bodyCount = Int(sqlite3_column_int(contentStmt, 1))
                    result.fullCount = Int(sqlite3_column_int(contentStmt, 2))
                    result.emlBytes = sqlite3_column_int64(contentStmt, 3)
                    result.removedCount = Int(sqlite3_column_int(contentStmt, 4))
                    result.removedBytes = sqlite3_column_int64(contentStmt, 5)
                }
                sqlite3_finalize(contentStmt)
            }

            var attachmentStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT COUNT(*), COALESCE(SUM(size), 0), COALESCE(SUM(CASE WHEN stored = 1 THEN size ELSE 0 END), 0) FROM attachments WHERE account_id = ?1;",
                -1,
                &attachmentStmt,
                nil
            ) == SQLITE_OK, let attachmentStmt {
                bindText(attachmentStmt, index: 1, id)
                if sqlite3_step(attachmentStmt) == SQLITE_ROW {
                    result.attachmentCount = Int(sqlite3_column_int(attachmentStmt, 0))
                    result.attachmentBytes = sqlite3_column_int64(attachmentStmt, 1)
                    result.storedAttachmentBytes = sqlite3_column_int64(attachmentStmt, 2)
                }
                sqlite3_finalize(attachmentStmt)
            }

            result.folderCount = scalarInt("SELECT COUNT(*) FROM folders WHERE account_id = ?1;", [.text(id)], on: db)
            // The index is one database; each account is charged its share by row count.
            let allRows = knownRows ?? scalarInt("SELECT COUNT(*) FROM messages;", [], on: db)
            if allRows > 0 {
                result.indexBytes = totalIndex * Int64(result.envelopeCount) / Int64(allRows)
            }

            var syncStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT watermark, last_checked_at, last_synced_at FROM account_sync_state WHERE account_id = ?1;",
                -1,
                &syncStmt,
                nil
            ) == SQLITE_OK, let syncStmt {
                bindText(syncStmt, index: 1, id)
                if sqlite3_step(syncStmt) == SQLITE_ROW {
                    result.watermark = columnText(syncStmt, 0)
                    result.lastCheckedAt = columnOptionalDate(syncStmt, 1)
                    result.lastSyncedAt = columnOptionalDate(syncStmt, 2)
                }
                sqlite3_finalize(syncStmt)
            }
            result.dailyBandwidthBytes = dailyBandwidthBytesLocked(accountID: id, on: db)
            return result
        }
    }

    func stats() -> MailboxCacheStats {
        let index = indexBytes()
        return read(MailboxCacheStats()) { db in
            var result = MailboxCacheStats()
            result.messageCount = scalarInt("SELECT COUNT(*) FROM messages;", [], on: db)
            result.contentCount = scalarInt("SELECT COUNT(*) FROM contents;", [], on: db)
            result.bodyCount = scalarInt("SELECT COUNT(*) FROM contents WHERE level >= 2;", [], on: db)
            result.folderCount = scalarInt("SELECT COUNT(*) FROM folders;", [], on: db)
            result.attachmentCount = scalarInt("SELECT COUNT(*) FROM attachments;", [], on: db)
            result.emlBytes = scalarInt64("SELECT COALESCE(SUM(eml_bytes), 0) FROM contents;", on: db)
            result.removedCount = scalarInt("SELECT COUNT(*) FROM contents WHERE removed_at IS NOT NULL;", [], on: db)
            result.removedBytes = scalarInt64("SELECT COALESCE(SUM(eml_bytes), 0) FROM contents WHERE removed_at IS NOT NULL;", on: db)
            result.storedAttachmentBytes = scalarInt64("""
                SELECT COALESCE(SUM(a.size), 0) FROM attachments a
                JOIN contents c ON c.account_id = a.account_id AND c.content_key = a.content_key
                WHERE a.stored = 1 AND c.level = 3 AND c.removed_at IS NULL;
                """, on: db)
            result.indexBytes = index

            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT MAX(last_synced_at) FROM account_sync_state;", -1, &stmt, nil) == SQLITE_OK, let stmt {
                if sqlite3_step(stmt) == SQLITE_ROW {
                    result.lastSyncAt = columnOptionalDate(stmt, 0)
                }
                sqlite3_finalize(stmt)
            }
            return result
        }
    }

    /// Clears the cache. Kept copies of removed mail stay and are listed again unless `keepRemoved` is false.
    func clearAll(accountID: UUID? = nil, keepRemoved: Bool = true) {
        lock.lock()
        guard let db else {
            lock.unlock()
            return
        }
        defer {
            if keepRemoved {
                reindexRemovedLocked(accountID: accountID, on: db)
            } else if let accountID {
                removedStore.deleteAccount(accountID)
            } else {
                removedStore.deleteAll()
            }
            lock.unlock()
            notifyChange()
        }

        if let accountID {
            let id = accountID.uuidString
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for sql in [
                "DELETE FROM messages_fts WHERE rowid IN (SELECT rowid FROM messages WHERE account_id = '\(id)');",
                "DELETE FROM contents WHERE account_id = '\(id)';",
                "DELETE FROM attachments WHERE account_id = '\(id)';",
                "DELETE FROM messages WHERE account_id = '\(id)';",
                "DELETE FROM folders WHERE account_id = '\(id)';",
                "DELETE FROM cached_queries WHERE account_id = '\(id)';",
                "DELETE FROM account_sync_state WHERE account_id = '\(id)';"
            ] {
                exec(sql, on: db)
            }
            exec("COMMIT;", on: db)
            emlStore.deleteAccount(accountID)
        } else {
            exec("BEGIN IMMEDIATE TRANSACTION;", on: db)
            for table in ["messages_fts", "contents", "attachments", "messages", "folders", "cached_queries", "account_sync_state"] {
                exec("DELETE FROM \(table);", on: db)
            }
            exec("COMMIT;", on: db)
            exec("VACUUM;", on: db)
            emlStore.deleteAll()
        }
    }

    // MARK: - Internal SQLite Helpers

    /// The cache before v3 (one SQLite file with bodies inside, plus an attachments folder) is not migrated.
    private static func removeLegacyCache(in directory: URL) {
        let fileManager = FileManager.default
        for name in ["envelope-index.sqlite", "envelope-index.sqlite-wal", "envelope-index.sqlite-shm", "attachments"] {
            let url = directory.appendingPathComponent(name)
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    private func openAndMigrate() {
        lock.lock()
        defer { lock.unlock() }

        try? FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            return
        }
        chmod(databaseURL.path, 0o600)
        self.db = handle

        exec("PRAGMA busy_timeout = 5000;", on: handle)
        exec("PRAGMA journal_mode = WAL;", on: handle)
        exec("PRAGMA synchronous = NORMAL;", on: handle)
        exec("PRAGMA foreign_keys = ON;", on: handle)

        let version = scalarInt("PRAGMA user_version;", [], on: handle)
        if version == 10 {
            exec("ALTER TABLE contents ADD COLUMN removed_at REAL;", on: handle)
        } else if version != 0 && version != Self.schemaVersion {
            for table in ["messages_fts", "contents", "attachments", "messages", "folders", "cached_queries", "account_sync_state", "account_bandwidth"] {
                exec("DROP TABLE IF EXISTS \(table);", on: handle)
            }
            emlStore.deleteAll()
        }

        let schema = """
        CREATE TABLE IF NOT EXISTS account_sync_state (
            account_id TEXT PRIMARY KEY,
            watermark TEXT,
            last_checked_at REAL,
            last_synced_at REAL
        );

        CREATE TABLE IF NOT EXISTS account_bandwidth (
            account_id TEXT NOT NULL,
            day_key TEXT NOT NULL,
            bytes_downloaded INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (account_id, day_key)
        );

        CREATE TABLE IF NOT EXISTS cached_queries (
            account_id TEXT NOT NULL,
            query_key TEXT NOT NULL,
            limit_fetched INTEGER NOT NULL DEFAULT 0,
            watermark TEXT,
            updated_at REAL NOT NULL,
            PRIMARY KEY (account_id, query_key)
        );

        CREATE TABLE IF NOT EXISTS folders (
            account_id TEXT NOT NULL,
            name TEXT NOT NULL,
            remote_id TEXT,
            kind TEXT NOT NULL,
            selectable INTEGER NOT NULL DEFAULT 1,
            messages INTEGER,
            unseen INTEGER,
            watermark TEXT,
            synced_count INTEGER NOT NULL DEFAULT 0,
            oldest_synced_at REAL,
            is_fully_synced INTEGER NOT NULL DEFAULT 0,
            last_synced_at REAL,
            uid_validity INTEGER,
            highest_modseq INTEGER,
            updated_at REAL NOT NULL,
            PRIMARY KEY (account_id, name)
        );

        CREATE TABLE IF NOT EXISTS messages (
            rowid INTEGER PRIMARY KEY AUTOINCREMENT,
            account_id TEXT NOT NULL,
            message_id TEXT NOT NULL,
            native_id TEXT NOT NULL,
            account_email TEXT NOT NULL,
            thread_id TEXT,
            from_addr TEXT NOT NULL,
            to_json TEXT NOT NULL,
            cc_json TEXT NOT NULL DEFAULT '[]',
            bcc_json TEXT NOT NULL DEFAULT '[]',
            subject TEXT NOT NULL,
            date_ts REAL,
            snippet TEXT NOT NULL,
            is_unread INTEGER NOT NULL DEFAULT 0,
            labels_json TEXT NOT NULL DEFAULT '[]',
            mailbox TEXT,
            mailbox_kind TEXT,
            rfc_message_id TEXT,
            content_key TEXT NOT NULL,
            uid INTEGER,
            updated_at REAL NOT NULL,
            UNIQUE (account_id, message_id)
        );

        CREATE INDEX IF NOT EXISTS idx_messages_account_mailbox_date
            ON messages (account_id, mailbox, date_ts DESC);
        CREATE INDEX IF NOT EXISTS idx_messages_account_kind_date
            ON messages (account_id, mailbox_kind, date_ts DESC);
        CREATE INDEX IF NOT EXISTS idx_messages_account_native
            ON messages (account_id, native_id);
        CREATE INDEX IF NOT EXISTS idx_messages_account_thread
            ON messages (account_id, thread_id);
        CREATE INDEX IF NOT EXISTS idx_messages_account_rfc
            ON messages (account_id, rfc_message_id);
        CREATE INDEX IF NOT EXISTS idx_messages_account_content
            ON messages (account_id, content_key);
        CREATE INDEX IF NOT EXISTS idx_messages_account_mailbox_uid
            ON messages (account_id, mailbox, uid);

        CREATE TABLE IF NOT EXISTS contents (
            account_id TEXT NOT NULL,
            content_key TEXT NOT NULL,
            level INTEGER NOT NULL,
            eml_path TEXT NOT NULL,
            eml_bytes INTEGER NOT NULL DEFAULT 0,
            raw_size INTEGER,
            body_text TEXT NOT NULL DEFAULT '',
            pinned INTEGER NOT NULL DEFAULT 0,
            removed_at REAL,
            updated_at REAL NOT NULL,
            PRIMARY KEY (account_id, content_key)
        );

        -- Covers the per-account counts and sizes, so they never read the large body_text rows.
        DROP INDEX IF EXISTS idx_contents_account_level;
        CREATE INDEX IF NOT EXISTS idx_contents_account_stats
            ON contents (account_id, level, eml_bytes, removed_at);

        CREATE TABLE IF NOT EXISTS attachments (
            account_id TEXT NOT NULL,
            content_key TEXT NOT NULL,
            part_id TEXT NOT NULL,
            filename TEXT NOT NULL,
            mime_type TEXT NOT NULL,
            size INTEGER NOT NULL DEFAULT 0,
            stored INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (account_id, content_key, part_id)
        );

        CREATE INDEX IF NOT EXISTS idx_attachments_size
            ON attachments (size DESC);

        CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
            from_addr,
            to_addrs,
            subject,
            snippet,
            body_text,
            tokenize = 'unicode61 remove_diacritics 2'
        );

        CREATE TABLE IF NOT EXISTS index_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """
        exec(schema, on: handle)
        exec("PRAGMA user_version = \(Self.schemaVersion);", on: handle)
        if version != 10 && version != Self.schemaVersion {
            run("INSERT OR REPLACE INTO index_meta (key, value) VALUES (?1, '1');", [.text(Self.segmentedIndexKey)], on: handle)
            reindexRemovedLocked(accountID: nil, on: handle)
        }

        // Tags live in their own file so wiping the index for a schema change never takes them.
        exec("ATTACH DATABASE '\(tagsURL.path.replacingOccurrences(of: "'", with: "''"))' AS tagdb;", on: handle)
        chmod(tagsURL.path, 0o600)
        exec("PRAGMA tagdb.journal_mode = WAL;", on: handle)
        exec(
            """
            CREATE TABLE IF NOT EXISTS tagdb.tags (
                key TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                color TEXT,
                created_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS tagdb.message_tags (
                account_id TEXT NOT NULL,
                content_key TEXT NOT NULL,
                tag_key TEXT NOT NULL,
                source TEXT NOT NULL,
                created_at REAL NOT NULL,
                PRIMARY KEY (account_id, content_key, tag_key)
            );
            CREATE INDEX IF NOT EXISTS tagdb.idx_message_tags_tag ON message_tags (tag_key, account_id);
            CREATE TABLE IF NOT EXISTS tagdb.thread_tags (
                account_id TEXT NOT NULL,
                thread_key TEXT NOT NULL,
                tag_key TEXT NOT NULL,
                source TEXT NOT NULL,
                created_at REAL NOT NULL,
                PRIMARY KEY (account_id, thread_key, tag_key)
            );
            CREATE INDEX IF NOT EXISTS tagdb.idx_thread_tags_tag ON thread_tags (tag_key, account_id);
            """,
            on: handle
        )
    }

    private func upsertRowLocked(
        _ summary: MailSummary,
        cc: [String] = [],
        bcc: [String] = [],
        contentKey: String,
        uid: UInt32?,
        now: Double,
        on db: OpaquePointer
    ) {
        let nativeID = MessageLocator.parse(summary.id).nativeID
        let mailbox = summary.mailbox ?? MessageLocator.parse(summary.id).imapFolder
        let kind = summary.mailboxKind ?? mailbox.map { MailboxMatcher.kind(ofName: $0).rawValue }
        let accountID = summary.accountID.uuidString

        // A row first saved without a Message-ID moves its stored content to the real key once it's known.
        if !contentKey.hasPrefix("id:"),
           let previous = scalarText("SELECT content_key FROM messages WHERE account_id = ?1 AND message_id = ?2;", [.text(accountID), .text(summary.id)], on: db),
           previous != contentKey, previous.hasPrefix("id:") {
            let targetExists = scalarInt("SELECT COUNT(*) FROM contents WHERE account_id = ?1 AND content_key = ?2;", [.text(accountID), .text(contentKey)], on: db) > 0
            if !targetExists {
                run("UPDATE contents SET content_key = ?3 WHERE account_id = ?1 AND content_key = ?2;", [.text(accountID), .text(previous), .text(contentKey)], on: db)
                run("UPDATE attachments SET content_key = ?3 WHERE account_id = ?1 AND content_key = ?2;", [.text(accountID), .text(previous), .text(contentKey)], on: db)
            }
        }

        let sql = """
        INSERT INTO messages (
            account_id, message_id, native_id, account_email, thread_id,
            from_addr, to_json, cc_json, bcc_json, subject, date_ts,
            snippet, is_unread, labels_json, mailbox, mailbox_kind, updated_at, rfc_message_id,
            content_key, uid
        )
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20)
        ON CONFLICT(account_id, message_id) DO UPDATE SET
            thread_id = COALESCE(excluded.thread_id, messages.thread_id),
            rfc_message_id = COALESCE(excluded.rfc_message_id, messages.rfc_message_id),
            from_addr = excluded.from_addr,
            to_json = excluded.to_json,
            cc_json = CASE WHEN excluded.cc_json = '[]' THEN messages.cc_json ELSE excluded.cc_json END,
            bcc_json = CASE WHEN excluded.bcc_json = '[]' THEN messages.bcc_json ELSE excluded.bcc_json END,
            subject = excluded.subject,
            date_ts = COALESCE(excluded.date_ts, messages.date_ts),
            snippet = CASE WHEN excluded.snippet = '' THEN messages.snippet ELSE excluded.snippet END,
            is_unread = excluded.is_unread,
            labels_json = excluded.labels_json,
            mailbox = COALESCE(excluded.mailbox, messages.mailbox),
            mailbox_kind = COALESCE(excluded.mailbox_kind, messages.mailbox_kind),
            content_key = CASE WHEN excluded.content_key LIKE 'id:%' THEN messages.content_key ELSE excluded.content_key END,
            uid = COALESCE(excluded.uid, messages.uid),
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindText(stmt, index: 1, accountID)
            bindText(stmt, index: 2, summary.id)
            bindText(stmt, index: 3, nativeID)
            bindText(stmt, index: 4, summary.accountEmail)
            bindOptionalText(stmt, index: 5, summary.threadID)
            bindText(stmt, index: 6, summary.from)
            bindText(stmt, index: 7, encodeStringArray(summary.to))
            bindText(stmt, index: 8, encodeStringArray(cc))
            bindText(stmt, index: 9, encodeStringArray(bcc))
            bindText(stmt, index: 10, summary.subject)
            bindOptionalDouble(stmt, index: 11, summary.date?.timeIntervalSince1970)
            bindText(stmt, index: 12, summary.snippet)
            sqlite3_bind_int(stmt, 13, summary.isUnread ? 1 : 0)
            bindText(stmt, index: 14, encodeStringArray(summary.labels))
            bindOptionalText(stmt, index: 15, mailbox)
            bindOptionalText(stmt, index: 16, kind)
            sqlite3_bind_double(stmt, 17, now)
            bindOptionalText(stmt, index: 18, summary.rfcMessageID)
            bindText(stmt, index: 19, contentKey)
            if let uid { sqlite3_bind_int64(stmt, 20, Int64(uid)) } else { sqlite3_bind_null(stmt, 20) }
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        if let rfcMessageID = summary.rfcMessageID {
            linkThreadLocked(accountID: accountID, messageID: summary.id, rfcMessageID: rfcMessageID, on: db)
        }
        refreshFTSLocked(accountID: accountID, messageID: summary.id, on: db)
    }

    private func replaceAttachmentsLocked(accountID: UUID, contentKey: String, _ attachments: [MailAttachmentMeta], stored: Bool, on db: OpaquePointer) {
        run("DELETE FROM attachments WHERE account_id = ?1 AND content_key = ?2;", [.text(accountID.uuidString), .text(contentKey)], on: db)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "INSERT OR REPLACE INTO attachments (account_id, content_key, part_id, filename, mime_type, size, stored) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        for meta in attachments {
            sqlite3_reset(stmt)
            bindText(stmt, index: 1, accountID.uuidString)
            bindText(stmt, index: 2, contentKey)
            bindText(stmt, index: 3, meta.id)
            bindText(stmt, index: 4, meta.filename)
            bindText(stmt, index: 5, meta.mimeType)
            sqlite3_bind_int64(stmt, 6, Int64(meta.size ?? 0))
            sqlite3_bind_int(stmt, 7, stored ? 1 : 0)
            _ = sqlite3_step(stmt)
        }
    }

    private func rowIDsLocked(accountID: String, contentKey: String, on db: OpaquePointer) -> [String] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT message_id FROM messages WHERE account_id = ?1 AND content_key = ?2;", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, accountID)
        bindText(stmt, index: 2, contentKey)
        var ids: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let id = columnText(stmt, 0) { ids.append(id) }
        }
        return ids
    }

    /// Some mailers reference only the parent, so a reply's thread id can name a message in the middle of the
    /// conversation. Adopt that message's thread when it is cached, and hand this message's thread to replies
    /// that named it.
    private func linkThreadLocked(accountID: String, messageID: String, rfcMessageID: String, on db: OpaquePointer) {
        let adoptParent = """
        UPDATE messages SET thread_id = (
            SELECT p.thread_id FROM messages p
            WHERE p.account_id = ?1 AND p.rfc_message_id = messages.thread_id AND p.thread_id IS NOT NULL
            LIMIT 1
        )
        WHERE account_id = ?1 AND message_id = ?2 AND thread_id != ?3 AND EXISTS (
            SELECT 1 FROM messages p
            WHERE p.account_id = ?1 AND p.rfc_message_id = messages.thread_id AND p.thread_id IS NOT NULL
        );
        """
        let passToReplies = """
        UPDATE messages SET thread_id = (SELECT t.thread_id FROM messages t WHERE t.account_id = ?1 AND t.message_id = ?2)
        WHERE account_id = ?1 AND thread_id = ?3 AND message_id != ?2
            AND (SELECT t.thread_id FROM messages t WHERE t.account_id = ?1 AND t.message_id = ?2) != ?3;
        """
        for sql in [adoptParent, passToReplies] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
            bindText(stmt, index: 1, accountID)
            bindText(stmt, index: 2, messageID)
            bindText(stmt, index: 3, rfcMessageID)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    private func refreshFTSLocked(accountID: String, messageID: String, on db: OpaquePointer) {
        let lookupSQL = """
        SELECT m.rowid, m.from_addr, m.to_json, m.subject, m.snippet, COALESCE(c.body_text, '')
        FROM messages m
        LEFT JOIN contents c
            ON m.account_id = c.account_id AND m.content_key = c.content_key
        WHERE m.account_id = ?1 AND m.message_id = ?2
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, lookupSQL, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        bindText(stmt, index: 1, accountID)
        bindText(stmt, index: 2, messageID)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            sqlite3_finalize(stmt)
            return
        }
        let rowid = sqlite3_column_int64(stmt, 0)
        let fromAddr = columnText(stmt, 1) ?? ""
        let toAddrs = decodeStringArray(columnText(stmt, 2)).joined(separator: " ")
        let subject = columnText(stmt, 3) ?? ""
        let snippet = columnText(stmt, 4) ?? ""
        let body = columnText(stmt, 5) ?? ""
        sqlite3_finalize(stmt)

        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM messages_fts WHERE rowid = ?1;", -1, &delStmt, nil) == SQLITE_OK, let delStmt {
            sqlite3_bind_int64(delStmt, 1, rowid)
            _ = sqlite3_step(delStmt)
            sqlite3_finalize(delStmt)
        }

        let insertSQL = """
        INSERT INTO messages_fts (rowid, from_addr, to_addrs, subject, snippet, body_text)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6);
        """
        var insStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, insertSQL, -1, &insStmt, nil) == SQLITE_OK, let insStmt {
            sqlite3_bind_int64(insStmt, 1, rowid)
            bindText(insStmt, index: 2, SearchSegmenter.segmented(fromAddr))
            bindText(insStmt, index: 3, SearchSegmenter.segmented(toAddrs))
            bindText(insStmt, index: 4, SearchSegmenter.segmented(subject))
            bindText(insStmt, index: 5, SearchSegmenter.segmented(snippet))
            bindText(insStmt, index: 6, SearchSegmenter.segmented(body))
            _ = sqlite3_step(insStmt)
            sqlite3_finalize(insStmt)
        }
    }

    private func updateLabelsLocked(
        accountID: UUID,
        id: String,
        add: [String],
        remove: [String],
        folder: String?,
        on db: OpaquePointer
    ) {
        let nativeID = MessageLocator.parse(id).cacheFallbackID
        let selectSQL = "SELECT message_id, labels_json, mailbox, mailbox_kind FROM messages WHERE account_id = ?1 AND (message_id = ?2 OR native_id = ?3) LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        bindText(stmt, index: 1, accountID.uuidString)
        bindText(stmt, index: 2, id)
        bindOptionalText(stmt, index: 3, nativeID)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            sqlite3_finalize(stmt)
            return
        }
        let messageID = columnText(stmt, 0) ?? id
        var labels = decodeStringArray(columnText(stmt, 1))
        var mailbox = columnText(stmt, 2)
        var mailboxKind = columnText(stmt, 3)
        sqlite3_finalize(stmt)

        for item in remove {
            labels.removeAll { $0.caseInsensitiveCompare(item) == .orderedSame }
        }
        for item in add where !labels.contains(where: { $0.caseInsensitiveCompare(item) == .orderedSame }) {
            labels.append(item)
        }
        if let folder, !folder.isEmpty {
            mailbox = folder
            mailboxKind = MailboxMatcher.kind(ofName: folder).rawValue
        }

        let updateSQL = "UPDATE messages SET labels_json = ?1, mailbox = ?2, mailbox_kind = ?3 WHERE account_id = ?4 AND message_id = ?5;"
        var upStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, updateSQL, -1, &upStmt, nil) == SQLITE_OK, let upStmt {
            bindText(upStmt, index: 1, encodeStringArray(labels))
            bindOptionalText(upStmt, index: 2, mailbox)
            bindOptionalText(upStmt, index: 3, mailboxKind)
            bindText(upStmt, index: 4, accountID.uuidString)
            bindText(upStmt, index: 5, messageID)
            _ = sqlite3_step(upStmt)
            sqlite3_finalize(upStmt)
        }
    }

    private func collectSummariesLocked(stmt: OpaquePointer, accountID: UUID) -> [MailSummary] {
        var hits: [MailSummary] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            hits.append(summaryLocked(stmt, accountID: accountID))
        }
        return hits
    }

    /// The current row's first 13 columns, in the order the summary queries select them.
    private func summaryLocked(_ stmt: OpaquePointer, accountID: UUID) -> MailSummary {
        MailSummary(
            id: columnText(stmt, 0) ?? "",
            accountID: accountID,
            accountEmail: columnText(stmt, 1) ?? "",
            threadID: columnText(stmt, 2),
            from: columnText(stmt, 3) ?? "",
            to: decodeStringArray(columnText(stmt, 4)),
            subject: columnText(stmt, 5) ?? "(no subject)",
            date: columnOptionalDate(stmt, 6),
            snippet: columnText(stmt, 7) ?? "",
            isUnread: sqlite3_column_int(stmt, 8) != 0,
            labels: decodeStringArray(columnText(stmt, 9)),
            mailbox: columnText(stmt, 10),
            mailboxKind: columnText(stmt, 11),
            rfcMessageID: sqlite3_column_count(stmt) > 12 ? columnText(stmt, 12) : nil
        )
    }

    private enum SQLBindValue {
        case text(String)
        case int(Int)
        case double(Double)
        case null
    }

    private func bind(_ values: [SQLBindValue], to stmt: OpaquePointer) {
        for (idx, value) in values.enumerated() {
            let pos = Int32(idx + 1)
            switch value {
            case .text(let s): bindText(stmt, index: pos, s)
            case .int(let i): sqlite3_bind_int64(stmt, pos, Int64(i))
            case .double(let d): sqlite3_bind_double(stmt, pos, d)
            case .null: sqlite3_bind_null(stmt, pos)
            }
        }
    }

    private func exec(_ sql: String, on db: OpaquePointer) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func run(_ sql: String, _ values: [SQLBindValue], on db: OpaquePointer) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bind(values, to: stmt)
        _ = sqlite3_step(stmt)
    }

    private func scalarInt(_ sql: String, _ values: [SQLBindValue], on db: OpaquePointer) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bind(values, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func scalarInt64(_ sql: String, on db: OpaquePointer) -> Int64 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    /// The first two text columns of every result row.
    private func rows(_ sql: String, _ values: [SQLBindValue], on db: OpaquePointer) -> [(String, String)] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(values, to: stmt)
        var result: [(String, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append((columnText(stmt, 0) ?? "", columnText(stmt, 1) ?? ""))
        }
        return result
    }

    private func scalarText(_ sql: String, _ values: [SQLBindValue], on db: OpaquePointer) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bind(values, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnText(stmt, 0)
    }

    /// Coalesced: a sync writes in many small batches, and each notification re-renders every cache-backed view.
    private func notifyChange() {
        guard self === MailboxCacheStore.shared else { return }
        notifyLock.lock()
        defer { notifyLock.unlock() }
        guard !notifyPending else { return }
        notifyPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.notifyLock.lock()
            self.notifyPending = false
            self.notifyLock.unlock()
            NotificationCenter.default.post(name: .mailboxCacheDidChange, object: nil)
        }
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT_DESTRUCTOR)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, index: Int32, _ value: String?) {
        if let value {
            bindText(stmt, index: index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer, index: Int32, _ value: Int?) {
        if let value {
            sqlite3_bind_int64(stmt, index, Int64(value))
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer, index: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cStr)
    }

    private func columnOptionalInt(_ stmt: OpaquePointer, _ index: Int32) -> Int? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int64(stmt, index))
    }

    private func columnOptionalDate(_ stmt: OpaquePointer, _ index: Int32) -> Date? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(stmt, index))
    }

    private func encodeStringArray(_ values: [String]) -> String {
        guard let data = try? JSONCoders.encoder.encode(values) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    private func decodeStringArray(_ raw: String?) -> [String] {
        guard let raw, let data = raw.data(using: .utf8),
              let values = try? JSONCoders.decoder.decode([String].self, from: data) else {
            return []
        }
        return values
    }
}

// MARK: - Export (Read-Only)

extension MailboxCacheStore: MailboxExportSource {
    func exportSnapshot(
        account: MailAccount,
        syncOptionTitle: String,
        isSyncing: Bool,
        syncProgressText: String?
    ) -> MailboxExportSnapshot {
        let fallback = MailboxExportSnapshot(
            accountEmail: account.email,
            syncOptionTitle: syncOptionTitle,
            lastSyncedAt: nil,
            isSyncing: isSyncing,
            syncProgressText: syncProgressText,
            totalMessages: 0,
            fullCount: 0,
            textOnlyCount: 0,
            headersOnlyCount: 0,
            emlBytes: 0
        )
        return read(fallback) { db in
            let id = account.id.uuidString
            var snap = fallback

            var stmt: OpaquePointer?
            let sql = """
            SELECT COUNT(*),
                   COALESCE(SUM(CASE WHEN c.level = 3 THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN c.level = 2 THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN c.level = 1 THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(c.eml_bytes), 0)
            FROM contents c
            WHERE c.account_id = ?1
              AND c.removed_at IS NULL
              AND EXISTS (
                  SELECT 1 FROM messages m
                  WHERE m.account_id = c.account_id AND m.content_key = c.content_key
              );
            """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                bindText(stmt, index: 1, id)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    snap.totalMessages = Int(sqlite3_column_int64(stmt, 0))
                    snap.fullCount = Int(sqlite3_column_int64(stmt, 1))
                    snap.textOnlyCount = Int(sqlite3_column_int64(stmt, 2))
                    snap.headersOnlyCount = Int(sqlite3_column_int64(stmt, 3))
                    snap.emlBytes = sqlite3_column_int64(stmt, 4)
                }
                sqlite3_finalize(stmt)
            }

            var syncStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT last_synced_at FROM account_sync_state WHERE account_id = ?1;",
                -1,
                &syncStmt,
                nil
            ) == SQLITE_OK, let syncStmt {
                bindText(syncStmt, index: 1, id)
                if sqlite3_step(syncStmt) == SQLITE_ROW {
                    snap.lastSyncedAt = columnOptionalDate(syncStmt, 0)
                }
                sqlite3_finalize(syncStmt)
            }
            return snap
        }
    }

    func totalExportableCount(accountID: UUID) -> Int {
        read(0) { db in
            let sql = """
            SELECT COUNT(*)
            FROM contents c
            WHERE c.account_id = ?1
              AND c.removed_at IS NULL
              AND EXISTS (
                  SELECT 1 FROM messages m
                  WHERE m.account_id = c.account_id AND m.content_key = c.content_key
              );
            """
            return scalarInt(sql, [.text(accountID.uuidString)], on: db)
        }
    }

    func fetchExportBatch(accountID: UUID, afterContentKey: String?, limit: Int) -> [ExportMessageRecord] {
        guard limit > 0 else { return [] }
        return read([]) { db in
            let accountStr = accountID.uuidString

            struct ContentMeta {
                var contentKey: String
                var level: EMLLevel
                var emlPath: String
                var emlBytes: Int64
            }

            var contents: [ContentMeta] = []
            contents.reserveCapacity(limit)

            let contentSQL: String
            if afterContentKey != nil {
                contentSQL = """
                SELECT c.content_key, c.level, c.eml_path, c.eml_bytes
                FROM contents c
                WHERE c.account_id = ?1
                  AND c.removed_at IS NULL
                  AND c.content_key > ?2
                  AND EXISTS (
                      SELECT 1 FROM messages m
                      WHERE m.account_id = c.account_id AND m.content_key = c.content_key
                  )
                ORDER BY c.content_key ASC
                LIMIT ?3;
                """
            } else {
                contentSQL = """
                SELECT c.content_key, c.level, c.eml_path, c.eml_bytes
                FROM contents c
                WHERE c.account_id = ?1
                  AND c.removed_at IS NULL
                  AND EXISTS (
                      SELECT 1 FROM messages m
                      WHERE m.account_id = c.account_id AND m.content_key = c.content_key
                  )
                ORDER BY c.content_key ASC
                LIMIT ?2;
                """
            }

            var cStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, contentSQL, -1, &cStmt, nil) == SQLITE_OK, let cStmt {
                bindText(cStmt, index: 1, accountStr)
                if let afterContentKey {
                    bindText(cStmt, index: 2, afterContentKey)
                    sqlite3_bind_int64(cStmt, 3, Int64(limit))
                } else {
                    sqlite3_bind_int64(cStmt, 2, Int64(limit))
                }
                while sqlite3_step(cStmt) == SQLITE_ROW {
                    guard let key = columnText(cStmt, 0) else { continue }
                    let rawLevel = Int(sqlite3_column_int(cStmt, 1))
                    let level = EMLLevel(rawValue: rawLevel) ?? .headers
                    contents.append(ContentMeta(
                        contentKey: key,
                        level: level,
                        emlPath: columnText(cStmt, 2) ?? "",
                        emlBytes: sqlite3_column_int64(cStmt, 3)
                    ))
                }
                sqlite3_finalize(cStmt)
            }

            guard !contents.isEmpty else { return [] }

            let keys = contents.map(\.contentKey)
            let placeholders = (0..<keys.count).map { "?\($0 + 2)" }.joined(separator: ",")

            struct RawRow {
                var contentKey: String
                var messageID: String
                var threadID: String?
                var from: String
                var to: [String]
                var cc: [String]
                var bcc: [String]
                var subject: String
                var date: Date?
                var snippet: String
                var isUnread: Bool
                var labels: [String]
                var mailbox: String?
                var mailboxKind: String?
                var rfcMessageID: String?
            }

            var rowsByKey: [String: [RawRow]] = [:]
            let msgSQL = """
            SELECT content_key, message_id, thread_id, from_addr, to_json, cc_json, bcc_json,
                   subject, date_ts, snippet, is_unread, labels_json, mailbox, mailbox_kind, rfc_message_id
            FROM messages
            WHERE account_id = ?1 AND content_key IN (\(placeholders));
            """
            var mStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, msgSQL, -1, &mStmt, nil) == SQLITE_OK, let mStmt {
                bindText(mStmt, index: 1, accountStr)
                for (i, key) in keys.enumerated() {
                    bindText(mStmt, index: Int32(i + 2), key)
                }
                while sqlite3_step(mStmt) == SQLITE_ROW {
                    guard let key = columnText(mStmt, 0) else { continue }
                    let row = RawRow(
                        contentKey: key,
                        messageID: columnText(mStmt, 1) ?? "",
                        threadID: columnText(mStmt, 2),
                        from: columnText(mStmt, 3) ?? "",
                        to: decodeStringArray(columnText(mStmt, 4)),
                        cc: decodeStringArray(columnText(mStmt, 5)),
                        bcc: decodeStringArray(columnText(mStmt, 6)),
                        subject: columnText(mStmt, 7) ?? "(no subject)",
                        date: columnOptionalDate(mStmt, 8),
                        snippet: columnText(mStmt, 9) ?? "",
                        isUnread: sqlite3_column_int(mStmt, 10) != 0,
                        labels: decodeStringArray(columnText(mStmt, 11)),
                        mailbox: columnText(mStmt, 12),
                        mailboxKind: columnText(mStmt, 13),
                        rfcMessageID: columnText(mStmt, 14)
                    )
                    rowsByKey[key, default: []].append(row)
                }
                sqlite3_finalize(mStmt)
            }

            var attachmentsByKey: [String: [ExportAttachmentInfo]] = [:]
            let attSQL = """
            SELECT content_key, part_id, filename, mime_type, size, stored
            FROM attachments
            WHERE account_id = ?1 AND content_key IN (\(placeholders))
            ORDER BY part_id ASC;
            """
            var aStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, attSQL, -1, &aStmt, nil) == SQLITE_OK, let aStmt {
                bindText(aStmt, index: 1, accountStr)
                for (i, key) in keys.enumerated() {
                    bindText(aStmt, index: Int32(i + 2), key)
                }
                while sqlite3_step(aStmt) == SQLITE_ROW {
                    guard let key = columnText(aStmt, 0) else { continue }
                    attachmentsByKey[key, default: []].append(ExportAttachmentInfo(
                        partID: columnText(aStmt, 1) ?? "",
                        filename: columnText(aStmt, 2) ?? "attachment",
                        mimeType: columnText(aStmt, 3) ?? "application/octet-stream",
                        size: sqlite3_column_int64(aStmt, 4),
                        stored: sqlite3_column_int(aStmt, 5) != 0
                    ))
                }
                sqlite3_finalize(aStmt)
            }

            var records: [ExportMessageRecord] = []
            records.reserveCapacity(contents.count)

            for item in contents {
                guard let copies = rowsByKey[item.contentKey], !copies.isEmpty else { continue }

                let memberships: [(name: String, kind: String?)] = copies.compactMap { row in
                    guard let box = row.mailbox, !box.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    return (box, row.mailboxKind)
                }
                let primaryFolder = ExportFolderHelper.primaryFolder(from: memberships)
                let primaryRow = copies.first { $0.mailbox == primaryFolder } ?? copies[0]

                var seenFolders = Set<String>()
                var uniqueFolders: [String] = []
                for m in memberships {
                    if seenFolders.insert(m.name.lowercased()).inserted {
                        uniqueFolders.append(m.name)
                    }
                }
                if uniqueFolders.isEmpty {
                    uniqueFolders = [primaryFolder]
                }

                var seenLabels = Set<String>()
                var mergedLabels: [String] = []
                var isStarred = false
                var isUnread = primaryRow.isUnread
                for copy in copies {
                    if copy.isUnread { isUnread = true }
                    for label in copy.labels {
                        let lower = label.lowercased()
                        if lower == "\\flagged" || lower == "starred" || lower == "flagged" {
                            isStarred = true
                        }
                        if seenLabels.insert(lower).inserted {
                            mergedLabels.append(label)
                        }
                    }
                }

                records.append(ExportMessageRecord(
                    contentKey: item.contentKey,
                    messageID: primaryRow.messageID,
                    rfcMessageID: primaryRow.rfcMessageID,
                    threadID: primaryRow.threadID,
                    primaryFolder: primaryFolder,
                    folders: uniqueFolders,
                    labels: mergedLabels,
                    from: primaryRow.from,
                    to: primaryRow.to,
                    cc: primaryRow.cc,
                    bcc: primaryRow.bcc,
                    subject: primaryRow.subject,
                    date: primaryRow.date,
                    snippet: primaryRow.snippet,
                    isUnread: isUnread,
                    isStarred: isStarred,
                    level: item.level,
                    emlPath: item.emlPath,
                    emlBytes: item.emlBytes,
                    attachments: attachmentsByKey[item.contentKey] ?? []
                ))
            }

            return records
        }
    }

    func readRawEML(relativePath: String) -> Data? {
        emlStore.read(relativePath)
    }
}
