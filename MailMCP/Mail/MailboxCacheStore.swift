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
    let emlStore: EMLStore
    /// Kept copies of removed mail. Outside the cache folder so wiping or clearing the cache leaves them alone.
    let removedStore: EMLStore

    private let lock = NSLock()
    private var db: OpaquePointer?
    /// Separate read-only connection so the UI never waits behind a sync write transaction (WAL lets readers run alongside the writer).
    private let readLock = NSLock()
    private var readDB: OpaquePointer?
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
    }

    deinit {
        close()
    }

    func close() {
        readLock.lock()
        if let reader = readDB {
            sqlite3_close(reader)
            readDB = nil
        }
        readLock.unlock()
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

    private func openReader() {
        lock.lock()
        let ready = db != nil
        lock.unlock()
        guard ready else { return }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            return
        }
        readLock.lock()
        readDB = handle
        readLock.unlock()
    }

    /// Runs a read on the reader connection, or on the writer (under its lock) if the reader couldn't be opened.
    private func read<T>(_ fallback: T, _ body: (OpaquePointer) -> T) -> T {
        readLock.lock()
        if let readDB {
            defer { readLock.unlock() }
            return body(readDB)
        }
        readLock.unlock()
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

    /// Stored messages above `level` that weren't opened, for re-storing at the lower level.
    func contentsAbove(accountID: UUID, level: EMLLevel, limit: Int) -> [(contentKey: String, path: String)] {
        read([]) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT content_key, eml_path FROM contents WHERE account_id = ?1 AND level > ?2 AND pinned = 0 AND removed_at IS NULL LIMIT ?3;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, accountID.uuidString)
            sqlite3_bind_int(stmt, 2, Int32(level.rawValue))
            sqlite3_bind_int(stmt, 3, Int32(max(limit, 1)))
            var rows: [(String, String)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                rows.append((columnText(stmt, 0) ?? "", columnText(stmt, 1) ?? ""))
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

    // MARK: - Local Search

    func search(
        accountID: UUID,
        mailboxes: [String]?,
        query: String,
        after: Date?,
        before: Date?,
        limit: Int
    ) -> [MailSummary] {
        read([]) { db in
            let parsed = ParsedCacheQuery.parse(query)
            var clauses: [String] = ["m.account_id = ?"]
            var bindings: [SQLBindValue] = [.text(accountID.uuidString)]

            if let mailboxes, !mailboxes.isEmpty {
                let nonAnywhere = mailboxes.filter { $0.lowercased() != "anywhere" && $0.lowercased() != "everywhere" }
                if !nonAnywhere.isEmpty {
                    var subClauses: [String] = []
                    for box in nonAnywhere {
                        let kind = MailboxMatcher.kind(ofName: box).rawValue
                        if kind != MailboxKind.other.rawValue {
                            subClauses.append("(LOWER(m.mailbox) = LOWER(?) OR LOWER(m.mailbox_kind) = LOWER(?))")
                            bindings.append(.text(box))
                            bindings.append(.text(kind))
                        } else {
                            subClauses.append("LOWER(m.mailbox) = LOWER(?)")
                            bindings.append(.text(box))
                        }
                    }
                    clauses.append("(" + subClauses.joined(separator: " OR ") + ")")
                }
            }

            if let unreadOnly = parsed.unreadOnly {
                clauses.append("m.is_unread = ?")
                bindings.append(.int(unreadOnly ? 1 : 0))
            }

            for fromFilter in parsed.fromTokens {
                clauses.append("LOWER(m.from_addr) LIKE ?")
                bindings.append(.text("%\(fromFilter.lowercased())%"))
            }

            for toFilter in parsed.toTokens {
                clauses.append("LOWER(m.to_json) LIKE ?")
                bindings.append(.text("%\(toFilter.lowercased())%"))
            }

            for subjectFilter in parsed.subjectTokens {
                clauses.append("LOWER(m.subject) LIKE ?")
                bindings.append(.text("%\(subjectFilter.lowercased())%"))
            }

            if let after {
                clauses.append("m.date_ts >= ?")
                bindings.append(.double(after.timeIntervalSince1970))
            }
            if let before {
                clauses.append("m.date_ts < ?")
                bindings.append(.double(before.timeIntervalSince1970))
            }

            var joinFTS = ""
            if !parsed.text.isEmpty {
                if let ftsExpr = parsed.text.ftsExpression {
                    joinFTS = "INNER JOIN messages_fts fts ON fts.rowid = m.rowid"
                    clauses.append("messages_fts MATCH ?")
                    bindings.append(.text(ftsExpr))
                } else {
                    let like = parsed.text.likeClause(columns: ["m.subject", "m.snippet", "m.from_addr"])
                    clauses.append(contentsOf: like.clauses)
                    bindings.append(contentsOf: like.bindings.map { .text($0) })
                }
            }

            let cap = max(limit, 1)
            let sql = """
            SELECT m.message_id, m.account_email, m.thread_id, m.from_addr, m.to_json,
                   m.subject, m.date_ts, m.snippet, m.is_unread, m.labels_json,
                   m.mailbox, m.mailbox_kind, m.rfc_message_id
            FROM messages m
            \(joinFTS)
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY COALESCE(m.date_ts, 0) DESC
            LIMIT \(cap);
            """

            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK || stmt == nil {
                // Fallback to LIKE if FTS syntax rejected a query token
                return searchWithLikeFallbackLocked(
                    accountID: accountID,
                    mailboxes: mailboxes,
                    parsed: parsed,
                    after: after,
                    before: before,
                    limit: cap,
                    on: db
                )
            }
            guard let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bind(bindings, to: stmt)
            return collectSummariesLocked(stmt: stmt, accountID: accountID)
        }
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
        """
        exec(schema, on: handle)
        exec("PRAGMA user_version = \(Self.schemaVersion);", on: handle)
        if version != 10 && version != Self.schemaVersion {
            reindexRemovedLocked(accountID: nil, on: handle)
        }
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
            bindText(insStmt, index: 2, fromAddr)
            bindText(insStmt, index: 3, toAddrs)
            bindText(insStmt, index: 4, subject)
            bindText(insStmt, index: 5, snippet)
            bindText(insStmt, index: 6, body)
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

    private func searchWithLikeFallbackLocked(
        accountID: UUID,
        mailboxes: [String]?,
        parsed: ParsedCacheQuery,
        after: Date?,
        before: Date?,
        limit: Int,
        on db: OpaquePointer
    ) -> [MailSummary] {
        var clauses: [String] = ["m.account_id = ?"]
        var bindings: [SQLBindValue] = [.text(accountID.uuidString)]

        if let mailboxes, !mailboxes.isEmpty {
            let nonAnywhere = mailboxes.filter { $0.lowercased() != "anywhere" && $0.lowercased() != "everywhere" }
            if !nonAnywhere.isEmpty {
                var subClauses: [String] = []
                for box in nonAnywhere {
                    let kind = MailboxMatcher.kind(ofName: box).rawValue
                    subClauses.append("(LOWER(m.mailbox) = LOWER(?) OR LOWER(m.mailbox_kind) = LOWER(?))")
                    bindings.append(.text(box))
                    bindings.append(.text(kind))
                }
                clauses.append("(" + subClauses.joined(separator: " OR ") + ")")
            }
        }
        let like = parsed.text.likeClause(columns: ["m.subject", "m.snippet", "m.from_addr"])
        clauses.append(contentsOf: like.clauses)
        bindings.append(contentsOf: like.bindings.map { .text($0) })
        if let after {
            clauses.append("m.date_ts >= ?")
            bindings.append(.double(after.timeIntervalSince1970))
        }
        if let before {
            clauses.append("m.date_ts < ?")
            bindings.append(.double(before.timeIntervalSince1970))
        }
        let sql = """
        SELECT m.message_id, m.account_email, m.thread_id, m.from_addr, m.to_json,
               m.subject, m.date_ts, m.snippet, m.is_unread, m.labels_json,
               m.mailbox, m.mailbox_kind, m.rfc_message_id
        FROM messages m
        WHERE \(clauses.joined(separator: " AND "))
        ORDER BY COALESCE(m.date_ts, 0) DESC
        LIMIT \(limit);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(bindings, to: stmt)
        return collectSummariesLocked(stmt: stmt, accountID: accountID)
    }

    private func collectSummariesLocked(stmt: OpaquePointer, accountID: UUID) -> [MailSummary] {
        var hits: [MailSummary] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            hits.append(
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
            )
        }
        return hits
    }

    private enum SQLBindValue {
        case text(String)
        case int(Int)
        case double(Double)
    }

    private func bind(_ values: [SQLBindValue], to stmt: OpaquePointer) {
        for (idx, value) in values.enumerated() {
            let pos = Int32(idx + 1)
            switch value {
            case .text(let s): bindText(stmt, index: pos, s)
            case .int(let i): sqlite3_bind_int64(stmt, pos, Int64(i))
            case .double(let d): sqlite3_bind_double(stmt, pos, d)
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
