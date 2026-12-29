import Foundation

/// How current one mailbox's local copy is. MCP reads answer from that copy only, so every answer carries this.
struct MailboxFreshness: Codable, Sendable {
    /// When the last complete sync pass finished; nil before the first one.
    var syncedAt: Date?
    /// idle, queued, or syncing.
    var syncState: String
    var syncProgress: String?
    /// Why the last pass stopped short (nil after a complete one).
    var syncIssue: String?
    /// The mailbox's sync option: headers, noAttachments, or everything.
    var syncOption: String
    /// False for Headers only: words in a body are found only in messages that were opened.
    var bodiesSearchable: Bool

    /// Pure in-memory sync state snapshot taken on `@MainActor` (zero SQLite or disk access).
    @MainActor
    static func memorySnapshot(_ account: MailAccount, state: AppState = .shared) -> MailboxFreshness {
        let scope = state.settings(for: account).cachePolicy.effective(for: account).scope
        let syncState: String
        if state.isSyncingCache(for: account) {
            syncState = "syncing"
        } else if state.isQueuedForSync(account) {
            syncState = "queued"
        } else {
            syncState = "idle"
        }
        return MailboxFreshness(
            syncedAt: nil,
            syncState: syncState,
            syncProgress: state.syncProgressMessage(for: account),
            syncIssue: state.syncIssue(for: account),
            syncOption: scope.rawValue,
            bodiesSearchable: scope != .headers
        )
    }

    /// Populates `syncedAt` from SQLite off the main actor.
    func withSyncedAt(accountID: UUID, store: MailboxCacheStore = .shared) -> MailboxFreshness {
        var copy = self
        copy.syncedAt = store.accountWatermark(accountID: accountID).lastSyncedAt
        return copy
    }

    @MainActor
    static func of(_ account: MailAccount, state: AppState = .shared, store: MailboxCacheStore = .shared) -> MailboxFreshness {
        memorySnapshot(account, state: state).withSyncedAt(accountID: account.id, store: store)
    }
}

struct LocalFolderCoverage: Codable, Sendable {
    var requested: String
    var kind: String
    var name: String
    /// When a sync pass last listed this folder.
    var syncedAt: Date?
    /// The folder's whole listing is stored; false while its first pass is still running.
    var complete: Bool
    /// How far back the stored listing reaches while it is incomplete.
    var oldestSyncedAt: Date?
    var error: String?
}

struct LocalAccountReport: Codable, Sendable {
    var account: String
    var accountID: String? = nil
    /// ok, no_matches, not_synced, or folder_not_found.
    var status: String
    var total: Int
    /// Every searched folder is completely stored, so no matches really means none.
    var complete: Bool
    /// Only the searched folders that aren't completely stored or weren't found.
    var incompleteFolders: [LocalFolderCoverage]?
    var freshness: MailboxFreshness
}

struct LocalSearchResponse: Codable, Sendable {
    var status: String
    var query: String
    var mailbox: String
    /// Matches across the selected accounts, each message counted once.
    var total: Int
    var returned: Int
    var limit: Int
    var hasMore: Bool
    var nextCursor: String?
    var accounts: [LocalAccountReport]
    var messages: [MailSummary]
    var note: String
}

struct LocalThreadsResponse: Codable, Sendable {
    var account: String
    var accountID: String
    var query: String
    var mailbox: String
    var total: Int
    var returned: Int
    var limit: Int
    var hasMore: Bool
    var nextCursor: String?
    var threads: [MailThread]
    var freshness: MailboxFreshness
}

struct LocalThreadResponse: Codable, Sendable {
    var account: String
    var accountID: String
    var threadID: String
    /// Messages in the conversation, each counted once.
    var total: Int
    var returned: Int
    var hasOlder: Bool
    var nextCursor: String?
    /// Oldest first.
    var messages: [MailMessage]
    /// Ids of messages in this page whose text couldn't be read.
    var unavailable: [String]
    var freshness: MailboxFreshness
    var note: String
}

struct LocalSearchRequest: Sendable {
    var query: String
    var mailbox: String
    var after: Date?
    var before: Date?
    var limit: Int?
    var cursor: LocalPagePosition?
}

/// Opaque page cursors for the local MCP reads. Each tool only accepts its own.
enum LocalCursor {
    static func encode(_ position: LocalPagePosition) -> String {
        wrap("m:\(position.date):\(position.rowID)")
    }

    static func encode(_ position: LocalThreadPosition) -> String {
        wrap("t:\(position.date):\(position.key)")
    }

    /// Newest messages of a conversation already returned.
    static func encode(olderThan returned: Int) -> String {
        wrap("o:\(returned)")
    }

    static func messagePosition(_ raw: String?) throws -> LocalPagePosition? {
        guard let parts = try fields(raw, tag: "m", count: 2) else { return nil }
        guard let date = Double(parts[0]), let row = Int64(parts[1]) else { throw invalid }
        return LocalPagePosition(date: date, rowID: row)
    }

    static func threadPosition(_ raw: String?) throws -> LocalThreadPosition? {
        guard let parts = try fields(raw, tag: "t", count: 2) else { return nil }
        guard let date = Double(parts[0]) else { throw invalid }
        return LocalThreadPosition(date: date, key: parts[1])
    }

    static func olderThan(_ raw: String?) throws -> Int {
        guard let parts = try fields(raw, tag: "o", count: 1) else { return 0 }
        guard let count = Int(parts[0]), count >= 0 else { throw invalid }
        return count
    }

    private static let invalid = MailMCPError.invalidInput("cursor isn't one this tool returned; pass nextCursor exactly, or omit it to start over")

    private static func wrap(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    /// The fields after `tag`; the last one keeps any colons (thread keys can contain them).
    private static func fields(_ raw: String?, tag: String, count: Int) throws -> [String]? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        guard let data = Data(base64Encoded: trimmed), let text = String(data: data, encoding: .utf8) else { throw invalid }
        let parts = text.split(separator: ":", maxSplits: count, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == count + 1, parts[0] == tag else { throw invalid }
        return Array(parts.dropFirst())
    }
}

/// MCP reads served from the local copy only. Nothing here reaches a mail server or starts a sync.
enum LocalMailSearch {
    static let defaultLimit = 20
    static let maxLimit = 100

    static func clampLimit(_ requested: Int?) -> Int {
        min(max(requested ?? defaultLimit, 1), maxLimit)
    }

    static func search(
        accounts: [(account: MailAccount, freshness: MailboxFreshness)],
        request: LocalSearchRequest,
        store: MailboxCacheStore = .shared
    ) throws -> LocalSearchResponse {
        let parsed = try MailQuery.parse(request.query)
        let mailbox = request.mailbox.isEmpty
            ? (parsed.mailboxes.isEmpty ? "everywhere" : parsed.mailboxes.joined(separator: ","))
            : request.mailbox
        let limit = clampLimit(request.limit)

        var reports: [LocalAccountReport] = []
        var hits: [LocalSearchHit] = []
        let keepCount = limit + 1
        for (account, freshness) in accounts {
            try Task.checkCancellation()
            let folders = coverage(account: account, mailbox: mailbox, store: store)
            let names = folders.filter { $0.error == nil }.map(\.name)
            var page = LocalSearchPage()
            if !names.isEmpty {
                page = store.searchPage(
                    accountID: account.id,
                    mailboxes: names,
                    query: parsed,
                    after: request.after,
                    before: request.before,
                    startingAfter: request.cursor,
                    limit: keepCount
                )
            }
            if !page.hits.isEmpty {
                hits.append(contentsOf: page.hits)
                if hits.count > keepCount {
                    hits.sort { $0.position.precedes($1.position) }
                    hits.removeLast(hits.count - keepCount)
                }
            }
            reports.append(report(account: account, folders: folders, total: page.total, freshness: freshness))
        }

        hits.sort { $0.position.precedes($1.position) }
        let page = Array(hits.prefix(limit))
        let hasMore = hits.count > limit
        let complete = reports.allSatisfy(\.complete)
        let status: String
        if !page.isEmpty {
            status = complete ? MailSearchStatus.ok : MailSearchStatus.partial
        } else if request.cursor == nil, !complete {
            status = MailSearchStatus.incomplete
        } else {
            status = MailSearchStatus.noMatches
        }
        var note: String
        switch status {
        case MailSearchStatus.ok:
            note = "Local results. Check each account's freshness.syncedAt; if it is too old for the question, call sync_accounts and search again."
        case MailSearchStatus.partial:
            note = "Local results, but some accounts or folders aren't completely stored yet (see accounts[].complete), so more matches may exist."
        case MailSearchStatus.incomplete:
            note = "No local matches, but some accounts or folders aren't completely stored yet. This is not the same as no matches; sync_accounts fills them in."
        default:
            note = "No matches in the local copy of the folders searched. Spam and Trash are included when mailbox=everywhere."
        }
        if parsed.readsAttachments, accounts.contains(where: { !$0.freshness.bodiesSearchable }) {
            note += " has:attachment and filename: only see messages whose content is stored; accounts with freshness.bodiesSearchable=false keep headers only."
        }
        if request.limit.map({ $0 > maxLimit }) == true {
            note += " limit is capped at \(maxLimit) per page; use nextCursor for more."
        }
        return LocalSearchResponse(
            status: status,
            query: request.query,
            mailbox: mailbox,
            total: reports.reduce(0) { $0 + $1.total },
            returned: page.count,
            limit: limit,
            hasMore: hasMore,
            nextCursor: hasMore ? page.last.map { LocalCursor.encode($0.position) } : nil,
            accounts: reports,
            messages: store.attachTags(page.map(\.summary)),
            note: note
        )
    }

    static func threads(
        account: MailAccount,
        freshness: MailboxFreshness,
        query: String,
        mailbox: String?,
        limit requested: Int?,
        cursor: LocalThreadPosition?,
        store: MailboxCacheStore = .shared
    ) throws -> LocalThreadsResponse {
        let parsed = try MailQuery.parse(query)
        let box = mailbox.flatMap { $0.isEmpty ? nil : $0 }
            ?? (parsed.mailboxes.isEmpty ? "INBOX" : parsed.mailboxes.joined(separator: ","))
        let limit = clampLimit(requested)
        let names = coverage(account: account, mailbox: box, store: store).filter { $0.error == nil }.map(\.name)
        var page = LocalThreadPage()
        if !names.isEmpty {
            page = store.threadPage(
                accountID: account.id,
                mailboxes: names,
                query: parsed,
                after: nil,
                before: nil,
                startingAfter: cursor,
                limit: limit + 1
            )
        }
        let shown = Array(page.threads.prefix(limit))
        let hasMore = page.threads.count > limit
        let threads = shown.map { hit -> MailThread in
            let members = store.attachTags(store.threadSummaries(accountID: account.id, threadID: hit.key, preferredMailbox: nil))
            var participants: [String] = []
            for member in members where !participants.contains(member.from) {
                participants.append(member.from)
            }
            let tags = Set(members.flatMap { $0.tags ?? [] }).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            return MailThread(
                id: hit.key,
                accountID: account.id,
                accountEmail: account.email,
                subject: hit.newest.subject,
                participants: participants.isEmpty ? [hit.newest.from] : participants,
                snippet: hit.newest.snippet,
                date: hit.newest.date,
                messageCount: max(members.count, hit.matched),
                isUnread: hit.hasUnread,
                tags: tags.isEmpty ? nil : tags
            )
        }
        return LocalThreadsResponse(
            account: account.email,
            accountID: account.id.uuidString,
            query: query,
            mailbox: box,
            total: page.total,
            returned: threads.count,
            limit: limit,
            hasMore: hasMore,
            nextCursor: hasMore ? shown.last.map { LocalCursor.encode(LocalThreadPosition(date: $0.lastDate, key: $0.key)) } : nil,
            threads: threads,
            freshness: freshness
        )
    }

    static func digest(
        account: MailAccount,
        limit: Int,
        snoozed: Set<String>,
        freshness: MailboxFreshness,
        store: MailboxCacheStore = .shared
    ) -> InboxDigest {
        let unread = store.searchPage(
            accountID: account.id,
            mailboxes: ["INBOX"],
            query: MailQuery(clauses: [[MailQuery.Term(atom: .unread)]]),
            after: nil,
            before: nil,
            startingAfter: nil,
            limit: limit + snoozed.count
        )
        let visible = unread.hits.map(\.summary).filter { !snoozed.contains($0.id) }
        let weekAgo = Date().addingTimeInterval(-7 * 24 * 3600)
        var senderCounts: [String: Int] = [:]
        for item in visible {
            senderCounts[item.from, default: 0] += 1
        }
        return InboxDigest(
            account: account.email,
            inboxTotal: store.messageCount(accountID: account.id, mailbox: "INBOX") ?? 0,
            inboxUnread: unread.total,
            snoozed: snoozed.count,
            needsReply: Array(visible.prefix(limit)),
            agingUnread: visible.prefix(limit).filter { ($0.date ?? Date()) < weekAgo },
            topSenders: senderCounts.map { MailContact(address: $0.key, name: $0.key, count: $0.value) }
                .sorted { $0.count > $1.count }
                .prefix(8)
                .map { $0 },
            note: "From the local Inbox. Snoozed messages are omitted from needsReply; top senders are counted over the unread sample. Digest does not change mail.",
            freshness: freshness
        )
    }

    /// A conversation's messages, deduplicated, oldest first: a thread id from list_threads or any message id in it.
    static func threadMembers(account: MailAccount, id: String, store: MailboxCacheStore = .shared) -> (key: String, members: [MailSummary]) {
        let direct = store.threadSummaries(accountID: account.id, threadID: id, preferredMailbox: nil, limit: 2000)
        if !direct.isEmpty { return (id, direct) }
        guard let key = store.threadKey(accountID: account.id, messageID: id) else { return (id, []) }
        let members = store.threadSummaries(accountID: account.id, threadID: key, preferredMailbox: nil, limit: 2000)
        if !members.isEmpty { return (key, members) }
        return (key, store.summary(accountID: account.id, id: id).map { [$0] } ?? [])
    }

    /// The newest `limit` messages after skipping the `skipNewest` already returned, oldest first.
    static func threadSlice(_ members: [MailSummary], skipNewest: Int, limit: Int) -> (slice: [MailSummary], hasOlder: Bool) {
        let end = max(members.count - skipNewest, 0)
        let start = max(end - limit, 0)
        return (Array(members[start..<end]), start > 0)
    }

    /// Every local match of a search in one account (one id per message), up to `cap`, for acting on all of them.
    static func allMatches(
        account: MailAccount,
        query: String,
        mailbox: String,
        cap: Int,
        store: MailboxCacheStore = .shared
    ) throws -> (ids: [String], total: Int) {
        let parsed = try MailQuery.parse(query)
        let box = mailbox.isEmpty ? (parsed.mailboxes.isEmpty ? "everywhere" : parsed.mailboxes.joined(separator: ",")) : mailbox
        let names = coverage(account: account, mailbox: box, store: store).filter { $0.error == nil }.map(\.name)
        guard !names.isEmpty else { return ([], 0) }
        let page = store.searchPage(accountID: account.id, mailboxes: names, query: parsed, after: nil, before: nil, startingAfter: nil, limit: cap)
        return (page.hits.map(\.summary.id), page.total)
    }

    private static func coverage(account: MailAccount, mailbox: String, store: MailboxCacheStore) -> [LocalFolderCoverage] {
        let cached = store.cachedFolders(accountID: account.id)
        guard !cached.isEmpty else { return [] }
        let hints = cached.map { FolderHint(name: $0.name, remoteID: $0.remoteID, kind: MailboxKind(rawValue: $0.kind)) }
        return MailboxMatcher.resolve(MailboxRequest.parse(mailbox), folders: hints).map { item in
            guard !item.name.isEmpty, let folder = cached.first(where: { $0.name == item.name }) else {
                return LocalFolderCoverage(
                    requested: item.requested,
                    kind: item.kind,
                    name: item.name,
                    complete: true,
                    error: "No folder \(item.requested) in the stored folder list"
                )
            }
            let complete = folder.isFullySynced || folder.name == MailboxCacheStore.removedFolder
            return LocalFolderCoverage(
                requested: item.requested,
                kind: item.kind,
                name: item.name,
                syncedAt: folder.lastSyncedAt,
                complete: complete,
                oldestSyncedAt: complete ? nil : folder.oldestSyncedAt
            )
        }
    }

    private static func report(account: MailAccount, folders: [LocalFolderCoverage], total: Int, freshness: MailboxFreshness) -> LocalAccountReport {
        let searched = folders.filter { $0.error == nil }
        let status: String
        if folders.isEmpty || (!searched.isEmpty && searched.allSatisfy({ $0.syncedAt == nil }) && total == 0) {
            status = "not_synced"
        } else if searched.isEmpty {
            status = "folder_not_found"
        } else {
            status = total > 0 ? MailSearchStatus.ok : MailSearchStatus.noMatches
        }
        let incomplete = folders.filter { !$0.complete || $0.error != nil }
        return LocalAccountReport(
            account: account.email,
            accountID: account.id.uuidString,
            status: status,
            total: total,
            complete: !searched.isEmpty && searched.allSatisfy(\.complete),
            incompleteFolders: incomplete.isEmpty ? nil : incomplete,
            freshness: freshness
        )
    }
}
