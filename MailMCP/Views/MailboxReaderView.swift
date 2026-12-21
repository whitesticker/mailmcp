import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ReaderFolder: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let title: String
    let systemImage: String
    let kind: MailboxKind
    let unseen: Int?
}

enum ReaderFolders {
    private static let hiddenNames: Set<String> = ["UNREAD", "CHAT", "[GMAIL]", "[GOOGLE MAIL]"]
    static let gmailSystemLabels: Set<String> = ["INBOX", "SENT", "DRAFT", "SPAM", "TRASH", "STARRED", "IMPORTANT", "UNREAD", "CHAT"]

    static func visible(_ folders: [MailFolderCount]) -> [ReaderFolder] {
        folders.compactMap { folder -> ReaderFolder? in
            let upper = folder.name.uppercased()
            guard folder.selectable, !hiddenNames.contains(upper), !upper.hasPrefix("CATEGORY_") else { return nil }
            let kind = MailboxMatcher.kind(ofName: folder.name)
            return ReaderFolder(
                name: folder.name,
                title: title(for: folder.name),
                systemImage: icon(for: folder.name, kind: kind),
                kind: kind,
                unseen: folder.unseen
            )
        }
        .sorted { lhs, rhs in
            let left = rank(lhs), right = rank(rhs)
            if left != right { return left < right }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    static func inboxName(in folders: [MailFolderCount]) -> String {
        folders.first { MailboxMatcher.kind(ofName: $0.name) == .inbox }?.name ?? "INBOX"
    }

    static func title(for name: String) -> String {
        switch name.uppercased() {
        case "INBOX": return "Inbox"
        case "SENT": return "Sent"
        case "DRAFT", "DRAFTS": return "Drafts"
        case "SPAM": return "Spam"
        case "TRASH": return "Trash"
        case "STARRED": return "Starred"
        case "IMPORTANT": return "Important"
        default:
            return name.split(separator: "/").last.map(String.init) ?? name
        }
    }

    private static func icon(for name: String, kind: MailboxKind) -> String {
        if name == MailboxCacheStore.removedFolder { return "externaldrive.badge.xmark" }
        switch name.uppercased() {
        case "STARRED": return "star"
        case "IMPORTANT": return "tag"
        default: break
        }
        switch kind {
        case .inbox: return "tray"
        case .drafts: return "doc"
        case .sent: return "paperplane"
        case .archive: return "archivebox"
        case .all: return "tray.full"
        case .spam: return "xmark.bin"
        case .trash: return "trash"
        case .other: return "folder"
        }
    }

    private static func rank(_ folder: ReaderFolder) -> Int {
        if folder.name == MailboxCacheStore.removedFolder { return 9 }
        switch folder.name.uppercased() {
        case "STARRED": return 1
        case "IMPORTANT": return 2
        default: break
        }
        switch folder.kind {
        case .inbox: return 0
        case .drafts: return 3
        case .sent: return 4
        case .archive: return 5
        case .all: return 6
        case .spam: return 7
        case .trash: return 8
        case .other: return 10
        }
    }
}

enum MailDisplayFormat {
    static func address(_ raw: String) -> (name: String, email: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close {
            let email = trimmed[trimmed.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            let name = trimmed[..<open].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            return (name.isEmpty ? email : name, email)
        }
        return (trimmed, trimmed)
    }

    static func initials(_ name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }.prefix(2)
        let letters = words.compactMap(\.first).map { String($0).uppercased() }.joined()
        return letters.isEmpty ? "?" : letters
    }

    static func listDate(_ date: Date?) -> String {
        guard let date else { return "" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return "Yesterday"
        }
        if let days = calendar.dateComponents([.day], from: date, to: Date()).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: Date()) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(date: .numeric, time: .omitted)
    }

    /// List preview text without a leading copy of the subject, which many senders repeat as the first line.
    static func preview(snippet: String, subject: String) -> String {
        let text = MailText.cleanSnippet(snippet)
        let title = collapsed(subject)
        guard !title.isEmpty,
              let range = text.range(of: title, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) else {
            return text
        }
        let rest = text[range.upperBound...].drop { " -–—:|·.!".contains($0) }
        return rest.count < 3 ? "" : String(rest)
    }

    private static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

struct ConversationRow: Identifiable, Equatable {
    var id: String { latest.id }
    let key: String
    let latest: MailSummary
    let memberIDs: [String]
    let isUnread: Bool
    var isStarred: Bool = false
    /// Messages in the conversation, including ones filed in other folders when the cache knows them.
    let count: Int
    /// Local tags on any listed message of the conversation.
    var tags: [String] = []
    /// Precomputed display strings so `MessageRow.body` never runs regexes or address parsing on hover/scroll.
    let displayFrom: String
    let displayRecipients: String
    let displaySnippet: String

    init(
        key: String,
        latest: MailSummary,
        memberIDs: [String],
        isUnread: Bool,
        isStarred: Bool = false,
        count: Int,
        tags: [String] = []
    ) {
        self.key = key
        self.latest = latest
        self.memberIDs = memberIDs
        self.isUnread = isUnread
        self.isStarred = isStarred
        self.count = count
        self.tags = tags
        let fromName = MailDisplayFormat.address(latest.from).name
        self.displayFrom = fromName.isEmpty ? "(unknown sender)" : fromName
        let recipientNames = latest.to.map { MailDisplayFormat.address($0).name }
        self.displayRecipients = recipientNames.isEmpty ? "(no recipients)" : "To: " + recipientNames.joined(separator: ", ")
        self.displaySnippet = MailDisplayFormat.preview(snippet: latest.snippet, subject: latest.subject)
    }
}

enum ReaderMutation {
    case readChanged(accountID: UUID, id: String, isUnread: Bool)
    case starChanged(accountID: UUID, id: String, isStarred: Bool)
    case removed(accountID: UUID, id: String)
    case tagsChanged(accountID: UUID)
}

@MainActor
final class MailboxReaderModel: ObservableObject {
    enum Removal {
        case archive
        case trash
        case move(String)
    }

    let accountID: UUID
    let folder: String
    /// Set when the list shows one local tag across every folder instead of a server folder.
    let tag: String?
    /// True when this model hosts reading/actions for an item picked from Global Search instead of listing a folder.
    let isSearchHost: Bool
    var onMutation: ((ReaderMutation) -> Void)?

    @Published private(set) var messages: [MailSummary] = [] {
        didSet {
            // A message opened from a link may be older than the loaded page; keep its row while it is open.
            if let linked, linked.id == selectedID, !messages.contains(where: { $0.id == linked.id }) {
                messages = Self.sorted(messages + [linked])
                return
            }
            rebuildRows()
            scheduleMetadataRefresh(force: false)
            // Toolbar actions only act on listed rows, so a conversation that leaves the list (e.g. filtered out by search) closes too.
            if let selectedID, !messages.contains(where: { $0.id == selectedID }),
               !(conversationKey.map { key in rows.contains { $0.key == key } } ?? false) {
                select(nil)
            }
        }
    }
    /// The list as Gmail shows it: one row per conversation, represented by its newest listed message.
    @Published private(set) var rows: [ConversationRow] = []
    /// Live in-folder filter text entered in Panel 2's search bar.
    @Published var filterQuery: String = "" {
        didSet {
            if filterQuery != oldValue {
                recomputeFilteredRows()
            }
        }
    }
    /// Cached result of filtering `rows` by `filterQuery` so view bodies never re-filter multiple times per frame.
    @Published private(set) var filteredRows: [ConversationRow] = []

    private func recomputeFilteredRows() {
        let q = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let next: [ConversationRow]
        if q.isEmpty {
            next = rows
        } else {
            next = rows.filter { row in
                let m = row.latest
                return m.subject.lowercased().contains(q)
                    || m.from.lowercased().contains(q)
                    || m.to.joined(separator: " ").lowercased().contains(q)
                    || m.snippet.lowercased().contains(q)
            }
        }
        if next != filteredRows {
            filteredRows = next
        }
    }
    /// The open conversation, oldest first, including messages filed in other folders (e.g. your replies in Sent).
    @Published private(set) var conversation: [MailSummary] = []
    private var conversationKey: String?
    private var canonicalThreads: [String: String] = [:]
    private var threadCounts: [String: Int] = [:]
    private var lastMetadataMessageIDs: [String] = []
    private var lastMetadataThreadIDs: Set<String> = []
    /// Mail-style: a conversation row shows every message stacked; a message picked under an expanded row shows alone.
    @Published private(set) var showsConversation = false
    /// Conversation rows expanded in the list to show their messages.
    @Published private(set) var expandedKeys: Set<String> = []
    /// Bodies for the stacked conversation view, by message id.
    @Published private(set) var conversationBodies: [String: MailMessage] = [:]
    /// The message a link pointed at, scrolled to and marked within the stacked conversation.
    @Published private(set) var focusedMessageID: String?
    private var bodyTasks: [String: Task<Void, Never>] = [:]
    private var childrenCache: [String: [MailSummary]] = [:]
    @Published private(set) var selectedID: String?
    @Published private(set) var openMessage: MailMessage?
    @Published private(set) var isRefreshing = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var isLoadingMessage = false
    /// Set once a message has taken long enough to load (usually a server fetch) that the reader should show it.
    @Published private(set) var isLoadingSlowly = false
    @Published private(set) var reachedEnd = false
    @Published private(set) var hasLoadedOnce = false
    @Published private(set) var listError: String?
    @Published private(set) var messageError: String?
    @Published private(set) var remoteAllowedMessageIDs: Set<String> = []
    /// Newer mail found by background sync, held back until the user clicks the new-mail pill.
    @Published private(set) var incoming: [MailSummary] = []
    /// Rows just inserted at the top; highlighted briefly.
    @Published private(set) var freshIDs: Set<String> = []
    @Published private(set) var scrollToTopRequest = 0
    /// Set when a link opens a message, until the list has scrolled to its row.
    @Published var pendingReveal = false
    @Published var actionError: String?
    /// Every local tag, for menus and chip colors.
    @Published private(set) var allTags: [TagSummary] = []
    /// Tags of listed messages by id (their own and their conversation's).
    @Published private(set) var messageTags: [String: [String]] = [:]
    @Published var newTagRequest: NewTagRequest?
    /// Per-attachment download progress/failure keyed by `"\(messageID)|\(attachmentID)"`.
    @Published private(set) var attachmentDownloads: [String: AttachmentDownloadState] = [:]
    /// Cached vs remote vs unavailable state per attachment, keyed by `"\(messageID)|\(attachmentID)"`.
    @Published private(set) var attachmentLocalStates: [String: AttachmentLocalState] = [:]
    /// Active "Save All" progress per message.
    @Published private(set) var saveAllProgress: [String: AttachmentBatchProgress] = [:]
    /// Inline failure banner per message, allowing quick retry right inside `AttachmentStrip`.
    @Published private(set) var attachmentFailures: [String: AttachmentFailureBanner] = [:]

    static let pageSize = 50
    private static let revealLimit = 2000
    private static let markReadDelayNs: UInt64 = 2_000_000_000

    private weak var appState: AppState?
    private var refreshTask: Task<Void, Never>?
    private var moreTask: Task<Void, Never>?
    private var messageTask: Task<Void, Never>?
    private var markReadTask: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?
    private var cacheReloadTask: Task<Void, Never>?
    private var conversationTask: Task<Void, Never>?
    private var childrenTasks: [String: Task<Void, Never>] = [:]
    private var pendingRemovals: Set<String> = []
    private var linked: MailSummary?
    private var started = false
    private var freshTask: Task<Void, Never>?

    init(accountID: UUID, folder: String, tag: String? = nil, isSearchHost: Bool = false) {
        self.accountID = accountID
        self.folder = folder
        self.tag = tag
        self.isSearchHost = isSearchHost
    }

    var account: MailAccount? { appState?.account(id: accountID) }
    var folderKind: MailboxKind { MailboxMatcher.kind(ofName: folder) }
    var selectedSummary: MailSummary? { selectedRow?.latest }
    var selectedRow: ConversationRow? {
        guard let key = conversationKey else { return nil }
        return rows.first { $0.key == key }
    }
    var showsRecipients: Bool { folderKind == .sent || folderKind == .drafts }

    private var cacheActive: Bool {
        guard let appState, let account else { return false }
        return appState.settings(for: account).cachePolicy.effective(for: account).cacheActive
    }

    private var effectiveFolder: String {
        if isSearchHost, let box = selectedSummary?.mailbox, !box.isEmpty { return box }
        return folder
    }

    private var effectiveFolderKind: MailboxKind {
        MailboxMatcher.kind(ofName: effectiveFolder)
    }

    /// The local folder of kept copies; nothing in it can go back to the server.
    var isRemovedFolder: Bool { effectiveFolder == MailboxCacheStore.removedFolder }

    var canArchive: Bool {
        guard let account, !isRemovedFolder else { return false }
        if account.provider == .gmail { return effectiveFolderKind == .inbox }
        return ![.archive, .all, .trash, .drafts].contains(effectiveFolderKind)
    }

    var canTrash: Bool { effectiveFolderKind != .trash }

    func moveDestinations() -> [ReaderFolder] {
        guard let appState, let account, !isRemovedFolder else { return [] }
        return ReaderFolders.visible(appState.mailFolders(for: account))
            .filter { $0.name != effectiveFolder && $0.name != MailboxCacheStore.removedFolder && $0.kind != .drafts && $0.kind != .sent }
    }

    func start(appState: AppState) {
        guard !started else { return }
        started = true
        self.appState = appState
        guard !isSearchHost else { return }
        paintFromCache()
        refresh()
        if let account {
            appState.refreshFolders(for: account)
        }
    }

    /// Loads a single search hit into this search-host reader so `MessageReadingPane` and `ReaderToolbar` work natively.
    func openSearchSummary(_ summary: MailSummary, appState: AppState) {
        if !started {
            started = true
            self.appState = appState
        }
        messages = [summary]
        selectRow(summary.id)
    }

    func stop() {
        for task in [refreshTask, moreTask, messageTask, markReadTask, freshTask, metadataTask, cacheReloadTask, conversationTask] {
            task?.cancel()
        }
        for task in bodyTasks.values { task.cancel() }
        bodyTasks = [:]
        for task in childrenTasks.values { task.cancel() }
        childrenTasks = [:]
    }

    func markAsOrder(messageID: String, targetOrder: OrderRecord? = nil) {
        appState?.markEmailAsOrder(accountID: accountID, messageID: messageID, targetOrder: targetOrder)
    }

    private func provider() throws -> any MailProviding {
        guard let appState, let account else {
            throw MailMCPError.invalidInput("This mailbox is no longer available.")
        }
        return try appState.provider(for: account)
    }

    // MARK: - List

    private nonisolated static func fetchCachedPage(
        accountID: UUID,
        folder: String,
        tag: String?,
        pendingRemovals: Set<String>,
        limit: Int
    ) -> [MailSummary] {
        MailboxCacheStore.$currentReadLane.withValue(.background) {
            if let tag {
                let query = MailQuery.lenient("tag:\"\(tag)\"")
                return MailboxCacheStore.shared.searchPage(
                    accountID: accountID, mailboxes: nil, query: query, after: nil, before: nil, startingAfter: nil, limit: limit
                )
                .hits.map(\.summary)
                .filter { !pendingRemovals.contains($0.id) }
            }
            return MailboxCacheStore.shared.search(
                accountID: accountID,
                mailboxes: [folder],
                query: "",
                after: nil,
                before: nil,
                limit: limit
            )
            .filter { !pendingRemovals.contains($0.id) }
        }
    }

    /// A tag list comes only from the local copy: tags aren't on any server.
    private func reloadTagged(limit: Int) {
        cacheReloadTask?.cancel()
        let accountID = accountID
        let folder = folder
        let tag = tag
        let removals = pendingRemovals
        cacheReloadTask = Task { [weak self] in
            let page = await Task.detached(priority: .userInitiated) {
                Self.fetchCachedPage(accountID: accountID, folder: folder, tag: tag, pendingRemovals: removals, limit: limit)
            }.value
            guard !Task.isCancelled, let self else { return }
            if page != self.messages { self.messages = page }
            self.reachedEnd = page.count < limit
            self.isRefreshing = false
            self.hasLoadedOnce = true
        }
    }

    private func paintFromCache() {
        if tag != nil {
            reloadTagged(limit: max(messages.count, Self.pageSize))
            return
        }
        guard cacheActive else { return }
        let accountID = accountID
        let folder = folder
        let removals = pendingRemovals
        let limit = max(messages.count, Self.pageSize)
        cacheReloadTask?.cancel()
        cacheReloadTask = Task { [weak self] in
            let cached = await Task.detached(priority: .userInitiated) {
                Self.fetchCachedPage(accountID: accountID, folder: folder, tag: nil, pendingRemovals: removals, limit: limit)
            }.value
            guard !Task.isCancelled, let self, !cached.isEmpty, self.messages.isEmpty else { return }
            self.messages = cached
        }
    }

    func refresh() {
        refreshTask?.cancel()
        listError = nil
        if tag != nil {
            reloadTagged(limit: max(messages.count, Self.pageSize))
            return
        }
        guard !isSearchHost else { return }
        isRefreshing = true
        refreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                let hits = try await self.provider().searchFoldered(
                    FolderSearchSpec(query: "", mailboxes: [self.folder], after: nil, before: nil, limit: Self.pageSize)
                )
                try Task.checkCancellation()
                self.applyFirstPage(hits)
            } catch {
                if Task.isCancelled { return }
                self.listError = error.localizedDescription
            }
            self.isRefreshing = false
            self.hasLoadedOnce = true
        }
    }

    private func applyFirstPage(_ hits: [MailSummary]) {
        let page = Self.sorted(hits.filter { !pendingRemovals.contains($0.id) })
        if hasLoadedOnce {
            let newer = newerThanShown(page)
            if !newer.isEmpty { highlight(Set(newer.map(\.id))) }
        }
        incoming = []
        if hits.count >= Self.pageSize, let oldest = page.last?.date {
            let ids = Set(page.map(\.id))
            messages = page + messages.filter { !ids.contains($0.id) && ($0.date ?? .distantPast) < oldest }
            reachedEnd = false
        } else {
            messages = page
            reachedEnd = true
        }
    }

    func loadMore() {
        // A linked message pinned below the loaded page doesn't count, or paging would skip everything above it.
        if tag != nil {
            if !reachedEnd { reloadTagged(limit: messages.count + Self.pageSize) }
            return
        }
        let paged = messages.filter { $0.id != linked?.id }
        guard !isSearchHost, !reachedEnd, !isLoadingMore, !isRefreshing, let oldest = (paged.isEmpty ? messages : paged).last?.date else { return }
        isLoadingMore = true
        moreTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isLoadingMore = false }
            do {
                let mail = try self.provider()
                // Gmail and IMAP date filters are day-granular, so overlap by a day and drop duplicates.
                let dayStart = Calendar.current.startOfDay(for: oldest)
                let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? oldest
                var fresh = try await self.fetchOlder(mail, before: nextDay)
                if fresh.isEmpty {
                    fresh = try await self.fetchOlder(mail, before: dayStart)
                }
                try Task.checkCancellation()
                if fresh.isEmpty {
                    self.reachedEnd = true
                } else {
                    self.messages = Self.sorted(self.messages + fresh)
                }
            } catch {
                if Task.isCancelled { return }
                self.listError = error.localizedDescription
            }
        }
    }

    private func fetchOlder(_ mail: any MailProviding, before: Date) async throws -> [MailSummary] {
        let hits = try await mail.searchFoldered(
            FolderSearchSpec(query: "", mailboxes: [folder], after: nil, before: before, limit: Self.pageSize)
        )
        let known = Set(messages.map(\.id))
        return hits.filter { !known.contains($0.id) && !pendingRemovals.contains($0.id) }
    }

    func cacheDidChange() {
        guard !isSearchHost else {
            refreshTags()
            return
        }
        if tag != nil {
            reloadTagged(limit: max(messages.count, Self.pageSize))
            refreshTags()
            return
        }
        cacheReloadTask?.cancel()
        cacheReloadTask = Task { [weak self] in
            // Coalesce rapid sync notifications off the main thread.
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            self.refreshTags()
            guard self.cacheActive, !self.isRefreshing, self.account != nil else { return }
            let accountID = self.accountID
            let folder = self.folder
            let removals = self.pendingRemovals
            let currentCount = max(self.messages.count, Self.pageSize)
            let limit = currentCount + self.incoming.count + Self.pageSize
            let cached = await Task.detached(priority: .utility) {
                Self.fetchCachedPage(accountID: accountID, folder: folder, tag: nil, pendingRemovals: removals, limit: limit)
            }.value
            guard !Task.isCancelled, !cached.isEmpty else { return }
            guard self.hasLoadedOnce, !self.messages.isEmpty else {
                let firstPage = Array(cached.prefix(max(self.messages.count, Self.pageSize)))
                if firstPage != self.messages { self.messages = firstPage }
                return
            }
            let held = Set(self.incoming.map(\.id))
            // Mail newer than the top row waits behind the pill so the list doesn't jump under the reader.
            let newer = self.newerThanShown(cached)
            let newerIDs = Set(newer.map(\.id))
            if !newer.isEmpty, newerIDs != held {
                self.incoming = newer
            }
            let pinnedRows = self.linked.map { pinned in cached.contains { $0.id == pinned.id } ? 0 : 1 } ?? 0
            let visible = Array(cached.filter { !newerIDs.contains($0.id) }.prefix(max(self.messages.count - pinnedRows, 0)))
            if visible != self.messages {
                self.messages = visible
            }
        }
    }

    /// Reveals held-back mail at the top of the list.
    func showIncoming() {
        guard !incoming.isEmpty else { return }
        let ids = Set(incoming.map(\.id))
        messages = Self.sorted(incoming + messages.filter { !ids.contains($0.id) })
        incoming = []
        highlight(ids)
        scrollToTopRequest &+= 1
    }

    private func newerThanShown(_ candidates: [MailSummary]) -> [MailSummary] {
        let shown = Set(messages.map(\.id))
        let top = messages.compactMap(\.date).max() ?? .distantPast
        return candidates.filter { !shown.contains($0.id) && ($0.date ?? .distantPast) > top }
    }

    private func highlight(_ ids: Set<String>) {
        freshIDs = ids
        freshTask?.cancel()
        freshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.8)) { self?.freshIDs = [] }
        }
    }

    private static func sorted(_ items: [MailSummary]) -> [MailSummary] {
        items.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    // MARK: - Conversations

    /// Drafts stay one row each; elsewhere messages group by thread id, following ids the cache has linked to their conversation.
    private func conversationKey(of message: MailSummary) -> String {
        guard folderKind != .drafts, let thread = message.threadID else { return message.id }
        return canonicalThreads[thread] ?? thread
    }

    /// Pure in-memory row rebuild using cached thread/tag metadata so optimistic local mutations and redraws never hit SQLite on MainActor.
    private func rebuildRows() {
        var groups: [String: [MailSummary]] = [:]
        var order: [String] = []
        for message in messages {
            let key = conversationKey(of: message)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(message)
        }
        let grouping = cacheActive && folderKind != .drafts
        let built = order.compactMap { key -> ConversationRow? in
            guard let members = groups[key], let latest = members.first else { return nil }
            var seen = Set<String>()
            let unique = members.filter { seen.insert(MailThread.copyKey($0)).inserted }
            var tags: [String] = []
            for member in members {
                for name in messageTags[member.id] ?? [] where !tags.contains(name) { tags.append(name) }
            }
            return ConversationRow(
                key: key,
                latest: latest,
                memberIDs: members.map(\.id),
                isUnread: members.contains(where: \.isUnread),
                isStarred: members.contains(where: \.isStarred),
                count: max(unique.count, grouping ? (threadCounts[key] ?? 0) : 0),
                tags: tags.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            )
        }
        childrenCache = [:]
        if built != rows {
            rows = built
            recomputeFilteredRows()
        }
        if let conversationKey {
            let listed = listedConversationMembers(key: conversationKey)
            if !listed.isEmpty {
                var merged = conversation.isEmpty ? listed : conversation
                for message in listed {
                    if let idx = merged.firstIndex(where: { $0.id == message.id }) {
                        merged[idx] = message
                    } else if let copy = merged.firstIndex(where: { MailThread.copyKey($0) == MailThread.copyKey(message) }) {
                        merged[copy] = message
                    } else {
                        merged.append(message)
                    }
                }
                merged.sort { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
                if merged != conversation { conversation = merged }
            }
        }
    }

    /// Loads canonical thread links, cross-folder thread counts, and local tags off the MainActor.
    private func scheduleMetadataRefresh(force: Bool) {
        let messageIDs = messages.map(\.id) + conversation.map(\.id) + (openMessage.map { [$0.id] } ?? [])
        let threadIDs = Set(messages.compactMap(\.threadID))
        if !force, messageIDs == lastMetadataMessageIDs, threadIDs == lastMetadataThreadIDs {
            return
        }
        lastMetadataMessageIDs = messageIDs
        lastMetadataThreadIDs = threadIDs

        let accountID = accountID
        let grouping = cacheActive && folderKind != .drafts
        let currentMessages = messages
        let isDrafts = folderKind == .drafts
        metadataTask?.cancel()
        metadataTask = Task { [weak self] in
            let fetched: (
                canonical: [String: String],
                counts: [String: Int],
                tagMap: [String: [String]],
                tagList: [TagSummary]
            ) = await Task.detached(priority: .userInitiated) {
                MailboxCacheStore.$currentReadLane.withValue(.background) {
                    let store = MailboxCacheStore.shared
                    let canonical = grouping ? store.canonicalThreadIDs(accountID: accountID, keys: threadIDs) : [:]
                    let orderKeys: Set<String> = Set(currentMessages.map { message in
                        guard !isDrafts, let thread = message.threadID else { return message.id }
                        return canonical[thread] ?? thread
                    })
                    let counts = grouping ? store.threadMessageCounts(accountID: accountID, threadIDs: orderKeys) : [:]
                    let tagMap = messageIDs.isEmpty ? [:] : store.tagsByMessage(accountID: accountID, ids: messageIDs)
                    let tagList = store.tagList()
                    return (canonical, counts, tagMap, tagList)
                }
            }.value
            guard !Task.isCancelled, let self else { return }
            let changed = fetched.canonical != self.canonicalThreads
                || fetched.counts != self.threadCounts
                || fetched.tagMap != self.messageTags
                || fetched.tagList != self.allTags
            if fetched.canonical != self.canonicalThreads { self.canonicalThreads = fetched.canonical }
            if fetched.counts != self.threadCounts { self.threadCounts = fetched.counts }
            if fetched.tagMap != self.messageTags { self.messageTags = fetched.tagMap }
            if fetched.tagList != self.allTags { self.allTags = fetched.tagList }
            if changed {
                self.rebuildRows()
            }
        }
    }

    // MARK: - Tags

    func refreshTags() {
        scheduleMetadataRefresh(force: true)
    }

    func tagColor(_ name: String) -> TagColor? {
        allTags.first { $0.id == TagName.key(name) }?.color
    }

    /// Tags of one message from the cached metadata map (never performs synchronous SQLite reads in view bodies).
    func tags(of id: String) -> [String] {
        messageTags[id] ?? []
    }

    /// Whether every message a tag action on `id` touches has the tag.
    func hasTag(_ name: String, id: String, conversation: Bool) -> Bool {
        let key = TagName.key(name)
        let ids = conversation ? memberIDs(of: id) : [id]
        return ids.allSatisfy { tags(of: $0).contains { TagName.key($0) == key } }
    }

    /// Tags a conversation (its later replies too) or one message; untagging clears both.
    func setTag(_ name: String, _ on: Bool, id: String, conversation: Bool) {
        guard let clean = try? TagName.validated(name) else {
            actionError = "Tag names can't be empty or contain quotes."
            return
        }
        let threadKey = conversation ? key(of: id) : nil
        let ids = conversation ? memberIDs(of: id) : [id]
        let accountID = accountID
        Task { [weak self] in
            _ = await Task.detached(priority: .userInitiated) {
                MailboxCacheStore.shared.applyTags(
                    accountID: accountID,
                    messageIDs: on && threadKey != nil ? [] : ids,
                    threadIDs: threadKey.map { [$0] } ?? [],
                    add: on ? [clean] : [],
                    remove: on ? [] : [clean],
                    source: "user"
                )
            }.value
            guard let self else { return }
            if self.tag != nil {
                self.reloadTagged(limit: max(self.messages.count, Self.pageSize))
            }
            self.refreshTags()
            self.onMutation?(.tagsChanged(accountID: accountID))
        }
    }

    private func key(of id: String) -> String? {
        if let message = messages.first(where: { $0.id == id }) { return conversationKey(of: message) }
        if conversation.contains(where: { $0.id == id }) { return conversationKey }
        return nil
    }

    /// Listed messages in the same conversation as `id`; row actions apply to all of them, as in Gmail.
    private func memberIDs(of id: String) -> [String] {
        guard let key = key(of: id), let row = rows.first(where: { $0.key == key }) else { return [id] }
        return row.memberIDs
    }

    /// What a toolbar or menu action on `id` touches: the one message when it was picked on its own, else its conversation.
    private func actionIDs(for id: String) -> [String] {
        if !showsConversation, id == selectedID, messages.contains(where: { $0.id == id }) { return [id] }
        return memberIDs(of: id)
    }

    /// An expanded row's messages, newest first, including ones filed in other folders (loaded asynchronously).
    func children(of row: ConversationRow) -> [MailSummary] {
        if let cached = childrenCache[row.key] { return cached }
        let listed = Array(listedConversationMembers(key: row.key).reversed())
        childrenCache[row.key] = listed
        if cacheActive, folderKind != .drafts, listed.contains(where: { $0.threadID != nil }), childrenTasks[row.key] == nil {
            let key = row.key
            let accountID = accountID
            let folder = folder
            let listedSnapshot = listed
            childrenTasks[key] = Task { [weak self] in
                let merged = await Task.detached(priority: .userInitiated) {
                    Self.mergeThreadSummaries(
                        accountID: accountID,
                        threadKey: key,
                        folder: folder,
                        listed: Array(listedSnapshot.reversed())
                    )
                }.value
                guard !Task.isCancelled, let self else { return }
                self.childrenTasks[key] = nil
                let newestFirst = Array(merged.reversed())
                if self.childrenCache[key] != newestFirst {
                    self.childrenCache[key] = newestFirst
                    self.objectWillChange.send()
                }
            }
        }
        return listed
    }

    func toggleExpanded(_ row: ConversationRow) {
        if expandedKeys.contains(row.key) {
            expandedKeys.remove(row.key)
        } else {
            expandedKeys.insert(row.key)
        }
    }

    /// Loads one stacked message's body; the cache answers first, so most open instantly.
    func loadConversationBody(_ id: String) {
        guard conversationBodies[id] == nil, bodyTasks[id] == nil else { return }
        if openMessage?.id == id, let openMessage {
            conversationBodies[id] = openMessage
            return
        }
        bodyTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer { self.bodyTasks[id] = nil }
            if let message = try? await self.provider().getMessage(id: id), !Task.isCancelled {
                self.conversationBodies[id] = message
            }
        }
    }

    /// Listed members for `key` from memory, oldest first.
    private func listedConversationMembers(key: String) -> [MailSummary] {
        let listed = rows.first { $0.key == key }.map { row in messages.filter { row.memberIDs.contains($0.id) } } ?? []
        return listed.reversed()
    }

    private nonisolated static func mergeThreadSummaries(
        accountID: UUID,
        threadKey: String,
        folder: String,
        listed: [MailSummary]
    ) -> [MailSummary] {
        var members = MailboxCacheStore.$currentReadLane.withValue(.background) {
            MailboxCacheStore.shared.threadSummaries(accountID: accountID, threadID: threadKey, preferredMailbox: folder)
        }
        for message in listed where !members.contains(where: { $0.id == message.id }) {
            if let copy = members.firstIndex(where: { MailThread.copyKey($0) == MailThread.copyKey(message) }) {
                members[copy] = message
            } else {
                members.append(message)
            }
        }
        return members.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    }

    private func openConversation(containing id: String, autoExpandIfMulti: Bool = false) {
        let key = key(of: id) ?? id
        guard key != conversationKey else { return }
        conversationKey = key
        conversationTask?.cancel()
        let listed = listedConversationMembers(key: key)
        conversation = listed
        for task in bodyTasks.values { task.cancel() }
        bodyTasks = [:]
        conversationBodies = [:]

        guard cacheActive, folderKind != .drafts, listed.contains(where: { $0.threadID != nil }) else { return }
        let accountID = accountID
        let folder = folder
        conversationTask = Task { [weak self] in
            let merged = await Task.detached(priority: .userInitiated) {
                Self.mergeThreadSummaries(accountID: accountID, threadKey: key, folder: folder, listed: listed)
            }.value
            guard !Task.isCancelled, let self, self.conversationKey == key else { return }
            if merged != self.conversation {
                self.conversation = merged
                if autoExpandIfMulti && merged.count > 1 && !self.showsConversation {
                    self.showsConversation = true
                    if let open = self.openMessage {
                        self.conversationBodies[open.id] = open
                    }
                }
                self.scheduleMetadataRefresh(force: false)
            }
        }
    }

    /// A row click shows the whole conversation, as Apple Mail does.
    func selectRow(_ id: String?) {
        guard let id else {
            select(nil)
            return
        }
        let key = key(of: id) ?? id
        guard key != conversationKey || selectedID == nil || !showsConversation else { return }
        focusedMessageID = nil
        openConversation(containing: id, autoExpandIfMulti: true)
        showsConversation = conversation.count > 1
        select(id)
    }

    /// A message picked under an expanded row shows on its own.
    func selectSingle(_ id: String) {
        if let row = rows.first(where: { childrenCache[$0.key]?.contains { $0.id == id } ?? false }) {
            openConversation(containing: row.id)
        }
        showsConversation = false
        focusedMessageID = nil
        if id == selectedID { return }
        select(id)
    }

    // MARK: - Reading

    func select(_ id: String?) {
        guard id != selectedID else { return }
        if id != linked?.id { linked = nil }
        markReadTask?.cancel()
        messageTask?.cancel()
        messageError = nil
        guard let id else {
            selectedID = nil
            conversationKey = nil
            conversationTask?.cancel()
            conversation = []
            showsConversation = false
            focusedMessageID = nil
            for task in bodyTasks.values { task.cancel() }
            bodyTasks = [:]
            conversationBodies = [:]
            openMessage = nil
            isLoadingMessage = false
            isLoadingSlowly = false
            return
        }
        openConversation(containing: id)
        selectedID = id
        // The previous message stays up until this one arrives so the reader (and its web view) isn't torn down per click.
        isLoadingMessage = true
        isLoadingSlowly = false
        messageTask = Task { [weak self] in
            guard let self else { return }
            let slowTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self, self.selectedID == id, self.isLoadingMessage else { return }
                self.isLoadingSlowly = true
            }
            defer { slowTimer.cancel() }
            do {
                let message = try await self.provider().getMessage(id: id)
                try Task.checkCancellation()
                self.openMessage = message
                self.isLoadingMessage = false
                self.isLoadingSlowly = false
                self.scheduleMetadataRefresh(force: false)
                if self.isUnread(id) || message.isUnread {
                    self.scheduleMarkRead(id)
                }
            } catch {
                if Task.isCancelled { return }
                self.openMessage = nil
                self.messageError = error.localizedDescription
                self.isLoadingMessage = false
                self.isLoadingSlowly = false
            }
        }
    }

    /// Loads cached mail down to `date`, so an older linked message shows in place instead of after a gap.
    private func fillFromCache(through date: Date?) {
        let paged = messages.filter { $0.id != linked?.id }
        guard let date, cacheActive, let oldest = paged.last?.date, date < oldest else { return }
        let known = Set(messages.map(\.id))
        let older = MailboxCacheStore.shared.search(
            accountID: accountID,
            mailboxes: [folder],
            query: "",
            after: date,
            before: oldest,
            limit: Self.revealLimit
        )
        .filter { !known.contains($0.id) && !pendingRemovals.contains($0.id) }
        if !older.isEmpty { messages = Self.sorted(messages + older) }
    }

    /// Shows a message opened from a `mailmcp://message` link, or why it couldn't be opened.
    func openLinked(_ request: MessageOpenRequest) {
        markReadTask?.cancel()
        messageTask?.cancel()
        isLoadingMessage = false
        isLoadingSlowly = false
        guard let message = request.message else {
            linked = nil
            selectedID = nil
            openMessage = nil
            messageError = request.error ?? "This message couldn’t be opened."
            return
        }
        fillFromCache(through: message.date)
        let summary = messages.first { $0.id == message.id } ?? MailSummary(
            id: message.id,
            accountID: message.accountID,
            accountEmail: message.accountEmail,
            threadID: message.threadID,
            from: message.from,
            to: message.to,
            subject: message.subject,
            date: message.date,
            snippet: MailText.preview(body: message.body, html: message.bodyHTML, subject: message.subject),
            isUnread: message.isUnread,
            labels: message.labels,
            mailbox: message.mailbox,
            mailboxKind: message.mailboxKind
        )
        linked = summary
        showsConversation = false
        selectedID = message.id
        messageError = nil
        openMessage = message
        if !messages.contains(where: { $0.id == message.id }) {
            messages = Self.sorted(messages + [summary])
        }
        openConversation(containing: message.id)
        showsConversation = conversation.count > 1
        focusedMessageID = showsConversation ? message.id : nil
        pendingReveal = true
        if summary.isUnread {
            scheduleMarkRead(message.id)
        }
    }

    /// Loads a single linked message into a standalone viewer window without loading folder history.
    /// Defaults to single-message view while resolving any conversation members so the user can toggle the full thread on demand.
    func loadStandaloneMessage(
        messageID: String,
        appState: AppState,
        onLoaded: ((MailMessage) -> Void)? = nil
    ) {
        if !started {
            started = true
            self.appState = appState
        }
        markReadTask?.cancel()
        messageTask?.cancel()
        linked = nil
        selectedID = nil
        openMessage = nil
        messageError = nil
        showsConversation = false
        focusedMessageID = nil
        conversationKey = nil
        conversation = []
        for task in bodyTasks.values { task.cancel() }
        bodyTasks = [:]
        conversationBodies = [:]
        isLoadingMessage = true
        isLoadingSlowly = false

        guard let account = appState.account(id: accountID) else {
            isLoadingMessage = false
            messageError = "This link is for a mailbox that isn’t in an unlocked vault on this Mac."
            return
        }

        messageTask = Task { [weak self] in
            guard let self else { return }
            do {
                let mail = try appState.provider(for: account)
                let message = try await MailDeadline.withTimeout(seconds: 30) {
                    try await mail.getMessage(id: messageID)
                }
                try Task.checkCancellation()
                let summary = MailSummary(
                    id: message.id,
                    accountID: message.accountID,
                    accountEmail: message.accountEmail,
                    threadID: message.threadID,
                    from: message.from,
                    to: message.to,
                    subject: message.subject,
                    date: message.date,
                    snippet: MailText.preview(body: message.body, html: message.bodyHTML, subject: message.subject),
                    isUnread: message.isUnread,
                    labels: message.labels,
                    mailbox: message.mailbox,
                    mailboxKind: message.mailboxKind
                )
                self.linked = summary
                self.messages = [summary]
                self.selectedID = message.id
                self.openMessage = message
                self.messageError = nil
                self.isLoadingMessage = false
                self.isLoadingSlowly = false
                self.openConversation(containing: message.id)
                self.conversationBodies[message.id] = message
                self.showsConversation = false
                self.focusedMessageID = message.id
                if summary.isUnread {
                    self.scheduleMarkRead(message.id)
                }
                onLoaded?(message)
            } catch {
                if Task.isCancelled { return }
                self.openMessage = nil
                self.isLoadingMessage = false
                self.isLoadingSlowly = false
                self.messageError = "This message couldn’t be found in \(account.email). \(error.localizedDescription)"
            }
        }
    }

    /// Toggles between single linked message view and full stacked conversation view when multiple messages exist in the thread.
    func setShowsConversation(_ show: Bool) {
        guard conversation.count > 1 else {
            showsConversation = false
            return
        }
        if show, let openMessage {
            conversationBodies[openMessage.id] = openMessage
            focusedMessageID = openMessage.id
        }
        showsConversation = show
    }

    func copyLink(id: String?) {
        guard let id else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MessageLink(accountID: accountID, messageID: id).url.absoluteString, forType: .string)
    }

    /// Opening a conversation reads all of it, as in Gmail.
    private func scheduleMarkRead(_ id: String) {
        markReadTask?.cancel()
        markReadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.markReadDelayNs)
            guard let self, !Task.isCancelled, self.selectedID == id else { return }
            for member in self.actionIDs(for: id) {
                await self.setRead(true, id: member)
            }
        }
    }

    /// `isUnread(_:)` for a row's context menu; the row already knows its conversation's state, so only the
    /// selected message is looked up.
    func isUnread(_ id: String, in row: ConversationRow) -> Bool {
        if !showsConversation, id == selectedID, let message = messages.first(where: { $0.id == id }) {
            return message.isUnread
        }
        return row.isUnread
    }

    /// Whether any listed message in `id`'s conversation is unread.
    func isUnread(_ id: String?) -> Bool {
        guard let id else { return false }
        let members = Set(actionIDs(for: id))
        return messages.contains { members.contains($0.id) && $0.isUnread }
    }

    /// Reads the whole conversation, or marks just its newest listed message unread.
    func toggleRead(id: String?) {
        guard let id else { return }
        if memberIDs(of: id).contains(selectedID ?? "") {
            markReadTask?.cancel()
        }
        if isUnread(id) {
            let members = actionIDs(for: id)
            Task { for member in members { await setRead(true, id: member) } }
        } else {
            let single = actionIDs(for: id).count == 1 && !showsConversation && id == selectedID
            let newest = single ? id : rows.first(where: { $0.memberIDs.contains(id) })?.latest.id ?? id
            Task { await setRead(false, id: newest) }
        }
    }

    private func setRead(_ read: Bool, id: String) async {
        guard let index = messages.firstIndex(where: { $0.id == id }), messages[index].isUnread == read else { return }
        let targetFolder = messages[index].mailbox ?? folder
        setUnreadLocally(id, unread: !read)
        onMutation?(.readChanged(accountID: accountID, id: id, isUnread: !read))
        do {
            try await provider().modify(id: id, action: read ? .markRead : .markUnread, label: nil)
            appState?.adjustUnseen(accountID: accountID, folder: targetFolder, delta: read ? -1 : 1)
        } catch {
            setUnreadLocally(id, unread: read)
            onMutation?(.readChanged(accountID: accountID, id: id, isUnread: read))
            actionError = error.localizedDescription
        }
    }

    private func setUnreadLocally(_ id: String, unread: Bool) {
        if let index = messages.firstIndex(where: { $0.id == id }) {
            messages[index].isUnread = unread
        }
        if linked?.id == id {
            linked?.isUnread = unread
        }
        if openMessage?.id == id {
            openMessage?.isUnread = unread
        }
    }

    // MARK: - Starred

    func isStarred(_ id: String, in row: ConversationRow) -> Bool {
        if !showsConversation, id == selectedID, let message = messages.first(where: { $0.id == id }) {
            return message.isStarred
        }
        return row.isStarred
    }

    func isStarred(_ id: String?) -> Bool {
        guard let id else { return false }
        let members = Set(actionIDs(for: id))
        return messages.contains { members.contains($0.id) && $0.isStarred }
    }

    /// Stars the newest message of the conversation (or the single selected message), or removes stars from every starred member.
    func toggleStar(id: String?) {
        guard let id else { return }
        if isStarred(id) {
            let members = actionIDs(for: id)
            Task { for member in members { await setStarred(false, id: member) } }
        } else {
            let single = actionIDs(for: id).count == 1 && !showsConversation && id == selectedID
            let newest = single ? id : rows.first(where: { $0.memberIDs.contains(id) })?.latest.id ?? id
            Task { await setStarred(true, id: newest) }
        }
    }

    private func setStarred(_ starred: Bool, id: String) async {
        guard let index = messages.firstIndex(where: { $0.id == id }), messages[index].isStarred != starred else { return }
        setStarredLocally(id, starred: starred)
        onMutation?(.starChanged(accountID: accountID, id: id, isStarred: starred))
        do {
            try await provider().modify(id: id, action: starred ? .star : .unstar, label: nil)
        } catch {
            setStarredLocally(id, starred: !starred)
            onMutation?(.starChanged(accountID: accountID, id: id, isStarred: !starred))
            actionError = error.localizedDescription
        }
    }

    private func setStarredLocally(_ id: String, starred: Bool) {
        let updateLabels: ([String]) -> [String] = { current in
            var labels = current
            if starred {
                let flag = MessageLocator.parse(id).isIMAP ? "\\Flagged" : "STARRED"
                if !labels.contains(where: { $0.caseInsensitiveCompare(flag) == .orderedSame }) {
                    labels.append(flag)
                }
            } else {
                labels.removeAll {
                    let lower = $0.lowercased()
                    return lower == "starred" || lower == "\\flagged" || lower == "flagged"
                }
            }
            return labels
        }
        if let index = messages.firstIndex(where: { $0.id == id }) {
            let current = messages[index].labels
            messages[index].labels = updateLabels(current)
        }
        if var item = linked, item.id == id {
            item.labels = updateLabels(item.labels)
            linked = item
        }
        if var open = openMessage, open.id == id {
            open.labels = updateLabels(open.labels)
            openMessage = open
        }
        if var body = conversationBodies[id] {
            body.labels = updateLabels(body.labels)
            conversationBodies[id] = body
        }
    }

    // MARK: - Triage

    /// Archives, trashes or moves every listed message in `id`'s conversation, then opens the next row.
    func remove(id: String?, _ removal: Removal) {
        guard let id else { return }
        let members = actionIDs(for: id)
        let rowIndex = rows.firstIndex { !Set($0.memberIDs).isDisjoint(with: members) }
        let wasOpen = selectedID.map { selected in members.contains(selected) || key(of: selected) == key(of: id) } ?? false
        for member in members {
            removeMessage(id: member, removal)
        }
        if wasOpen {
            let next = rowIndex.flatMap { rows.indices.contains($0) ? rows[$0].id : rows.last?.id }
            select(nil)
            selectRow(next)
        }
    }

    private func removeMessage(id: String, _ removal: Removal) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        let removed = messages[index]
        let sourceFolder = removed.mailbox ?? folder
        if linked?.id == id { linked = nil }
        pendingRemovals.insert(id)
        messages.remove(at: index)
        onMutation?(.removed(accountID: accountID, id: id))
        let removeLabels = labelsToRemoveOnMove()
        Task { [weak self] in
            guard let self else { return }
            defer { self.pendingRemovals.remove(id) }
            do {
                let mail = try self.provider()
                switch removal {
                case .archive:
                    try await mail.modify(id: id, action: .archive, label: nil)
                case .trash:
                    try await mail.modify(id: id, action: .trash, label: nil)
                case .move(let destination):
                    try await mail.fileMessage(id: id, folder: destination, addLabels: [], removeLabels: removeLabels)
                }
                if removed.isUnread {
                    self.appState?.adjustUnseen(accountID: self.accountID, folder: sourceFolder, delta: -1)
                    if case .move(let destination) = removal {
                        self.appState?.adjustUnseen(accountID: self.accountID, folder: destination, delta: 1)
                    }
                }
            } catch {
                self.messages = Self.sorted(self.messages + [removed])
                self.actionError = error.localizedDescription
            }
        }
    }

    /// Gmail "move" only adds a label, so leaving a user label has to drop it explicitly.
    private func labelsToRemoveOnMove() -> [String] {
        guard account?.provider == .gmail,
              folderKind == .other,
              !ReaderFolders.gmailSystemLabels.contains(folder.uppercased()) else { return [] }
        return [folder]
    }

    // MARK: - Remote content

    func allowsRemoteContent(for message: MailMessage) -> Bool {
        if remoteAllowedMessageIDs.contains(message.id) { return true }
        let sender = MailDisplayFormat.address(message.from).email.lowercased()
        return account?.trustedImageSenders.contains(sender) ?? false
    }

    func loadRemoteContent(for message: MailMessage) {
        remoteAllowedMessageIDs.insert(message.id)
    }

    func trustSender(of message: MailMessage) {
        let sender = MailDisplayFormat.address(message.from).email.lowercased()
        guard !sender.isEmpty else { return }
        appState?.updateAccountSync(accountID: accountID) { account in
            if !account.trustedImageSenders.contains(sender) {
                account.trustedImageSenders.append(sender)
            }
        }
    }

    // MARK: - Attachments

    private static func attachmentKey(messageID: String, attachmentID: String) -> String {
        "\(messageID)|\(attachmentID)"
    }

    func attachmentDownloadState(messageID: String, attachmentID: String) -> AttachmentDownloadState {
        attachmentDownloads[Self.attachmentKey(messageID: messageID, attachmentID: attachmentID)] ?? .idle
    }

    func attachmentLocalState(messageID: String, attachmentID: String) -> AttachmentLocalState {
        attachmentLocalStates[Self.attachmentKey(messageID: messageID, attachmentID: attachmentID)] ?? .remote
    }

    func refreshAttachmentLocalStates(for message: MailMessage) {
        guard !message.attachments.isEmpty else { return }
        let accountID = message.accountID
        let messageID = message.id
        let attachments = message.attachments
        Task.detached(priority: .utility) {
            let states = MailboxCacheStore.shared.attachmentLocalStates(
                accountID: accountID,
                messageID: messageID,
                attachments: attachments
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                for (attID, state) in states {
                    let key = Self.attachmentKey(messageID: messageID, attachmentID: attID)
                    if self.attachmentLocalStates[key] != .cached || state == .cached {
                        self.attachmentLocalStates[key] = state
                    }
                }
            }
        }
    }

    func dismissAttachmentFailure(for messageID: String) {
        if let banner = attachmentFailures.removeValue(forKey: messageID) {
            let key = Self.attachmentKey(messageID: messageID, attachmentID: banner.attachment.id)
            if case .failed = attachmentDownloads[key] {
                attachmentDownloads[key] = .idle
            }
        }
    }

    func retryAttachmentFailure(in message: MailMessage) {
        guard let banner = attachmentFailures[message.id] else { return }
        dismissAttachmentFailure(for: message.id)
        if let destination = banner.destinationURL {
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.writeAttachment(banner.attachment, in: message, to: destination)
                } catch {
                    self.recordAttachmentFailure(banner.attachment, in: message, destination: destination, error: error)
                }
            }
        } else {
            openAttachment(banner.attachment, in: message)
        }
    }

    private func recordAttachmentFailure(
        _ attachment: MailAttachmentMeta,
        in message: MailMessage,
        destination: URL? = nil,
        error: Error
    ) {
        let key = Self.attachmentKey(messageID: message.id, attachmentID: attachment.id)
        let reason = error.localizedDescription
        attachmentDownloads[key] = .failed(reason)
        attachmentFailures[message.id] = AttachmentFailureBanner(
            attachment: attachment,
            message: reason,
            destinationURL: destination
        )
    }

    /// Attachments are written where the user chooses, or briefly to a private temporary folder to preview or open
    /// them (docs/sync-retention.md).
    func saveAttachment(_ attachment: MailAttachmentMeta, in message: MailMessage) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.safeFilename(attachment.filename)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.writeAttachment(attachment, in: message, to: url)
            } catch {
                self.recordAttachmentFailure(attachment, in: message, destination: url, error: error)
            }
        }
    }

    /// Every attachment into a folder the user picks; names that already exist there get a number.
    func saveAllAttachments(in message: MailMessage) {
        guard !message.attachments.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save"
        panel.message = "Choose where to save \(message.attachments.count) attachments"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task { [weak self] in
            guard let self else { return }
            let total = message.attachments.count
            var used = Set<String>()
            defer { self.saveAllProgress.removeValue(forKey: message.id) }
            for (index, attachment) in message.attachments.enumerated() {
                self.saveAllProgress[message.id] = AttachmentBatchProgress(
                    completed: index,
                    total: total,
                    currentFilename: attachment.filename
                )
                let url = Self.unusedURL(in: folder, name: Self.safeFilename(attachment.filename), taken: &used)
                do {
                    try await self.writeAttachment(attachment, in: message, to: url)
                } catch {
                    self.recordAttachmentFailure(attachment, in: message, destination: url, error: error)
                    return
                }
            }
            self.saveAllProgress[message.id] = AttachmentBatchProgress(completed: total, total: total, currentFilename: "")
        }
    }

    /// Opens a temporary copy in the attachment's default app, as Mail does.
    func openAttachment(_ attachment: MailAttachmentMeta, in message: MailMessage) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await self.temporaryCopy(of: attachment, in: message, purpose: .open)
                NSWorkspace.shared.open(url)
            } catch {
                self.recordAttachmentFailure(attachment, in: message, error: error)
            }
        }
    }

    /// A copy for Quick Look or another app. Preview copies go when the preview closes; the rest when MailMCP next starts.
    func temporaryCopy(of attachment: MailAttachmentMeta, in message: MailMessage, purpose: AttachmentFiles.Purpose) async throws -> URL {
        let folder = try AttachmentFiles.newFolder(for: purpose)
        let url = folder.appendingPathComponent(Self.safeFilename(attachment.filename))
        try await writeAttachment(attachment, in: message, to: url)
        return url
    }

    private static func unusedURL(in folder: URL, name: String, taken: inout Set<String>) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = name
        var number = 2
        while taken.contains(candidate.lowercased()) || FileManager.default.fileExists(atPath: folder.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            number += 1
        }
        taken.insert(candidate.lowercased())
        return folder.appendingPathComponent(candidate)
    }

    private func writeAttachment(_ attachment: MailAttachmentMeta, in message: MailMessage, to url: URL) async throws {
        let key = Self.attachmentKey(messageID: message.id, attachmentID: attachment.id)
        let isLocal = attachmentLocalStates[key] == .cached
        attachmentFailures.removeValue(forKey: message.id)
        if !isLocal {
            attachmentDownloads[key] = .downloading(progress: nil)
        }
        do {
            try await AttachmentFiles.write(
                attachment.id,
                filename: attachment.filename,
                messageID: message.id,
                expectedSize: attachment.size,
                from: provider(),
                to: url
            ) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.attachmentDownloads[key]?.isDownloading == true else { return }
                    self.attachmentDownloads[key] = .downloading(progress: fraction)
                }
            }
            attachmentDownloads[key] = .idle
            attachmentLocalStates[key] = .cached
            refreshAttachmentLocalStates(for: message)
        } catch {
            attachmentDownloads[key] = .failed(error.localizedDescription)
            throw error
        }
    }

    private static func safeFilename(_ name: String) -> String {
        AttachmentFiles.safeFilename(name)
    }
}

/// Hosts the active `MailboxReaderModel` shared between Panel 2 and Panel 3.
@MainActor
final class ActiveMailboxCoordinator: ObservableObject {
    @Published private(set) var model: MailboxReaderModel?

    private var activeAccountID: UUID?
    private var activeFolder: String?

    func activate(accountID: UUID, folder: String, appState: AppState) {
        if activeAccountID == accountID, activeFolder == folder, let existing = model {
            consumeOpenRequest(appState: appState, model: existing)
            return
        }
        model?.stop()
        activeAccountID = accountID
        activeFolder = folder
        let fresh = MailboxReaderModel(accountID: accountID, folder: folder, tag: nil)
        model = fresh
        fresh.start(appState: appState)
        consumeOpenRequest(appState: appState, model: fresh)
    }

    func deactivate() {
        model?.stop()
        model = nil
        activeAccountID = nil
        activeFolder = nil
    }

    func cacheDidChange() {
        model?.cacheDidChange()
    }

    func consumeOpenRequest(appState: AppState, model target: MailboxReaderModel? = nil) {
        guard let request = appState.messageOpenRequest,
              request.accountID == activeAccountID,
              request.folder == activeFolder,
              let reader = target ?? model else { return }
        appState.messageOpenRequest = nil
        reader.openLinked(request)
    }
}

/// Panel 2 for an individual mailbox folder: filter bar, compact sync status + Sync button, and message list.
struct MailboxFolderListColumn: View {
    @EnvironmentObject private var appState: AppState
    let account: MailAccount
    let folder: String
    @ObservedObject var model: MailboxReaderModel
    @State private var showSyncPopover = false

    private var folderTitle: String { ReaderFolders.title(for: folder) }

    var body: some View {
        let status = MailboxStatus(account: account, appState: appState)
        let isSyncing = model.isRefreshing || status.kind == .syncing
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                UnifiedPanelSearchBar(
                    text: $model.filterQuery,
                    placeholder: "Filter \(folderTitle)…"
                )

                // Compact sync status bar with inline Sync action
                HStack(spacing: 8) {
                    Button {
                        showSyncPopover.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            MailboxStatusIndicator(status: status)
                            if let badge = status.badge {
                                Text(badge.title)
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(badge.prominent ? Color.accentColor : .secondary)
                            }
                            Text(status.lines.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(status.kind == .error ? Color.red : .secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Mailbox sync & cache status")
                    .popover(isPresented: $showSyncPopover, arrowEdge: .bottom) {
                        MailboxInfoCard(account: account)
                            .environmentObject(appState)
                            .padding(6)
                            .frame(width: 260)
                    }

                    Spacer(minLength: 4)

                    Button {
                        model.refresh()
                        Task { await appState.syncMailboxCacheNow(account: account) }
                    } label: {
                        HStack(spacing: 4) {
                            if isSyncing {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                                    .frame(width: 11, height: 11)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.caption2)
                            }
                            Text(isSyncing ? "Syncing…" : "Sync")
                                .font(.caption.weight(isSyncing ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .foregroundStyle(isSyncing ? Color.accentColor : .primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(isSyncing ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSyncing)
                    .keyboardShortcut("r", modifiers: .command)
                    .help("Sync this mailbox now")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))

            Divider()

            HStack {
                let count = model.filteredRows.count
                Text("\(folderTitle) · \(count) \(count == 1 ? "conversation" : "conversations")")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if !model.filterQuery.isEmpty {
                    Button("Clear") { model.filterQuery = "" }
                        .font(.caption2)
                        .buttonStyle(.link)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            MessageListPane(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// Panel 3 for an individual mailbox folder: standard reading pane with unified toolbar.
struct MailboxReadingDetailColumn: View {
    @ObservedObject var model: MailboxReaderModel

    var body: some View {
        MessageReadingPane(model: model)
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .toolbar { ReaderToolbar(model: model) }
            .modifier(ReaderAlerts(model: model))
    }
}

struct MailboxReaderView: View {
    @EnvironmentObject private var appState: AppState
    let account: MailAccount
    let folder: String
    let tag: String?
    @StateObject private var model: MailboxReaderModel
    @AppStorage("reader.listColumnWidth") private var listWidth: Double = 340

    private static let listRange: ClosedRange<Double> = 240...600
    private static let readerMinWidth: Double = 300

    init(account: MailAccount, folder: String, tag: String? = nil) {
        self.account = account
        self.folder = folder
        self.tag = tag
        _model = StateObject(wrappedValue: MailboxReaderModel(accountID: account.id, folder: folder, tag: tag))
    }

    private var title: String { tag ?? ReaderFolders.title(for: folder) }

    var body: some View {
        GeometryReader { geometry in
            let available = Double(geometry.size.width) - Double(ColumnResizeHandle.hitWidth)
            let width = max(Self.listRange.lowerBound, min(listWidth, available - Self.readerMinWidth))
            HStack(spacing: 0) {
                MessageListPane(model: model)
                    .frame(width: width)
                ColumnResizeHandle(width: $listWidth, range: Self.listRange)
                MessageReadingPane(model: model)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
        }
        .navigationTitle(title)
        .onChange(of: appState.cacheRevision) { _, _ in model.cacheDidChange() }
        .onChange(of: appState.messageOpenRequest) { _, _ in consumeOpenRequest() }
        .onAppear {
            model.start(appState: appState)
            consumeOpenRequest()
        }
        .onDisappear { model.stop() }
        .toolbar { ReaderToolbar(model: model) }
        .modifier(ReaderAlerts(model: model))
    }

    private func consumeOpenRequest() {
        guard let request = appState.messageOpenRequest,
              request.accountID == account.id, request.folder == folder else { return }
        appState.messageOpenRequest = nil
        model.openLinked(request)
    }
}

/// The action and new-tag alerts of one reader model.
struct ReaderAlerts: ViewModifier {
    @ObservedObject var model: MailboxReaderModel
    @State private var newTagName = ""

    func body(content: Content) -> some View {
        content
            .alert(
                "Couldn’t complete that",
                isPresented: Binding(get: { model.actionError != nil }, set: { if !$0 { model.actionError = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.actionError ?? "")
            }
            .alert(
                "New Tag",
                isPresented: Binding(get: { model.newTagRequest != nil }, set: { if !$0 { model.newTagRequest = nil } })
            ) {
                TextField("Name", text: $newTagName)
                Button("Add") {
                    if let request = model.newTagRequest {
                        model.setTag(newTagName, true, id: request.messageID, conversation: request.conversation)
                    }
                    newTagName = ""
                }
                Button("Cancel", role: .cancel) { newTagName = "" }
            } message: {
                Text("Tags stay on this Mac. Use / to nest, like travel/2026.")
            }
    }
}

/// Per-mail triage actions for the selected message of one reader model (unified on Panel 3 across all views).
struct ReaderToolbar: ToolbarContent {
    @ObservedObject var model: MailboxReaderModel

    var body: some ToolbarContent {
        ToolbarItemGroup {
            Button {
                model.remove(id: model.selectedID, .archive)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
            .help("Archive")
            .keyboardShortcut("a", modifiers: [.control, .command])
            .disabled(model.selectedSummary == nil || !model.canArchive)

            Button {
                model.remove(id: model.selectedID, .trash)
            } label: {
                Label(model.isRemovedFolder ? "Delete Kept Copy" : "Move to Trash", systemImage: "trash")
            }
            .help("Move to Trash")
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(model.selectedSummary == nil || !model.canTrash)

            Button {
                model.toggleRead(id: model.selectedID)
            } label: {
                if model.isUnread(model.selectedID) {
                    Label("Mark as Read", systemImage: "envelope.open")
                } else {
                    Label("Mark as Unread", systemImage: "envelope.badge")
                }
            }
            .help(model.isUnread(model.selectedID) ? "Mark as Read" : "Mark as Unread")
            .keyboardShortcut("u", modifiers: [.shift, .command])
            .disabled(model.selectedSummary == nil)

            Button {
                model.toggleStar(id: model.selectedID)
            } label: {
                if model.isStarred(model.selectedID) {
                    Label("Remove Star", systemImage: "star.fill")
                        .foregroundStyle(.yellow)
                } else {
                    Label("Star", systemImage: "star")
                }
            }
            .help(model.isStarred(model.selectedID) ? "Remove Star" : "Star")
            .keyboardShortcut("l", modifiers: [.shift, .command])
            .disabled(model.selectedSummary == nil)

            Menu {
                ForEach(model.moveDestinations()) { destination in
                    Button {
                        model.remove(id: model.selectedID, .move(destination.name))
                    } label: {
                        Label(destination.title, systemImage: destination.systemImage)
                    }
                }
            } label: {
                Label("Move to", systemImage: "folder")
            }
            .help("Move to folder")
            .disabled(model.selectedSummary == nil)

            Menu {
                if let id = model.selectedID {
                    TagMenuItems(model: model, id: id, conversation: model.showsConversation)
                }
            } label: {
                Label("Tag", systemImage: "tag")
            }
            .help(model.showsConversation ? "Tag this conversation" : "Tag this message")
            .disabled(model.selectedSummary == nil)
        }
    }
}

struct MessageListPane: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: MailboxReaderModel
    var isSelectionVisible: Bool = true
    var onSelect: (() -> Void)? = nil

    var body: some View {
        Group {
            if model.messages.isEmpty {
                emptyState
            } else if model.filteredRows.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Messages", systemImage: "magnifyingglass")
                } description: {
                    Text("No messages in this folder match “\(model.filterQuery)”.")
                } actions: {
                    Button("Clear Filter") { model.filterQuery = "" }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    messageList
                        .onChange(of: model.scrollToTopRequest) { _, _ in
                            guard let first = model.filteredRows.first?.id else { return }
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) {
                                proxy.scrollTo(first, anchor: .top)
                            }
                        }
                        .onChange(of: model.pendingReveal) { _, _ in reveal(proxy) }
                        .onAppear { reveal(proxy) }
                }
            }
        }
        .overlay(alignment: .top) {
            banner
                .padding(.top, 8)
                .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: bannerKey)
        }
        .safeAreaInset(edge: .bottom) {
            if let error = model.listError, !model.messages.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .lineLimit(2)
                    Spacer()
                    Button("Retry") { model.refresh() }
                }
                .font(.caption)
                .padding(8)
                .background(.bar)
            }
        }
    }

    private var syncText: String? {
        guard let account = model.account, appState.isSyncingCache(for: account) else { return nil }
        return appState.syncProgressMessage(for: account) ?? "Syncing…"
    }

    private var bannerKey: String {
        if !model.incoming.isEmpty { return "new\(model.incoming.count)" }
        if let syncText { return "sync:\(syncText)" }
        return model.isRefreshing && !model.messages.isEmpty ? "refresh" : "none"
    }

    @ViewBuilder
    private var banner: some View {
        if !model.incoming.isEmpty {
            NewMailPill(messages: model.incoming) { model.showIncoming() }
                .transition(.move(edge: .top).combined(with: .opacity))
        } else if let syncText {
            StatusPill(text: syncText)
                .transition(.move(edge: .top).combined(with: .opacity))
        } else if model.isRefreshing && !model.messages.isEmpty {
            StatusPill(text: "Checking for new mail…")
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var messageList: some View {
        // Menus are built with every row on every redraw, not when opened, so shared work happens once here.
        let destinations = model.moveDestinations()
        let recentOrders = appState.recentCachedOrdersForPromotion(limit: 12)
        let visibleRows = model.filteredRows
        return List(selection: selection) {
                    ForEach(visibleRows) { row in
                        MessageRow(
                            row: row,
                            showsRecipients: model.showsRecipients,
                            isExpanded: model.expandedKeys.contains(row.key),
                            tagColor: model.tagColor,
                            onToggleStar: { model.toggleStar(id: row.latest.id) },
                            toggle: { model.toggleExpanded(row) }
                        )
                        .tag(row.id as String?)
                        .listRowBackground(
                            model.freshIDs.contains(row.id) ? Color.accentColor.opacity(0.14) : Color.clear
                        )
                        .contextMenu { ReaderRowMenu(model: model, message: row.latest, row: row, destinations: destinations, recentOrders: recentOrders, conversation: true) }
                        if model.expandedKeys.contains(row.key) {
                            ForEach(model.children(of: row)) { child in
                                ConversationChildRow(
                                    message: child,
                                    folder: model.folder,
                                    ownAddress: model.account?.email,
                                    onToggleStar: { model.toggleStar(id: child.id) }
                                )
                                    .tag(Self.childTag(child.id) as String?)
                                    .id(Self.childTag(child.id))
                                    .contextMenu { ReaderRowMenu(model: model, message: child, row: row, destinations: destinations, recentOrders: recentOrders, conversation: false) }
                            }
                        }
                    }
                    if !model.reachedEnd {
                        HStack {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Spacer()
                        }
                        .onAppear { model.loadMore() }
                    }
                }
                .listStyle(.inset)
                .onDeleteCommand {
                    if model.canTrash { model.remove(id: model.selectedID, .trash) }
                }
    }

    private static let childPrefix = "child|"

    /// Scrolls a linked message's row into view once the list has laid it out.
    private func reveal(_ proxy: ScrollViewProxy) {
        guard model.pendingReveal else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            if let target = selection.wrappedValue {
                proxy.scrollTo(target, anchor: .center)
            }
            model.pendingReveal = false
        }
    }

    private static func childTag(_ id: String) -> String { childPrefix + id }

    /// Conversation rows select the whole conversation; rows under an expanded conversation select one message.
    private var selection: Binding<String?> {
        Binding(
            get: {
                guard isSelectionVisible, let id = model.selectedID, let row = model.selectedRow else { return nil }
                if !model.showsConversation, model.expandedKeys.contains(row.key) { return Self.childTag(id) }
                return row.id
            },
            set: { value in
                if let value {
                    onSelect?()
                    if value.hasPrefix(Self.childPrefix) {
                        model.selectSingle(String(value.dropFirst(Self.childPrefix.count)))
                    } else {
                        model.selectRow(value)
                    }
                } else {
                    model.selectRow(nil)
                }
            }
        )
    }

    @ViewBuilder
    private var emptyState: some View {
        if model.isRefreshing && !model.hasLoadedOnce {
            ProgressView("Loading messages…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = model.listError {
            ContentUnavailableView {
                Label("Couldn’t load messages", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { model.refresh() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("No Messages", systemImage: "tray")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// A list row's context menu; `conversation` is false for a message under an expanded conversation.
struct ReaderRowMenu: View {
    let model: MailboxReaderModel
    let message: MailSummary
    let row: ConversationRow
    let destinations: [ReaderFolder]
    var recentOrders: [OrderRecord] = []
    let conversation: Bool

    var body: some View {
        Button(model.isUnread(message.id, in: row) ? "Mark as Read" : "Mark as Unread") {
            model.toggleRead(id: message.id)
        }
        Button(model.isStarred(message.id, in: row) ? "Remove Star" : "Star") {
            model.toggleStar(id: message.id)
        }
        Button("Copy Link") { model.copyLink(id: message.id) }
        Menu(conversation && row.count > 1 ? "Tag Conversation" : "Tag") {
            TagMenuItems(model: model, id: message.id, conversation: conversation)
        }
        MarkAsOrderMenuItems(
            recentOrders: recentOrders,
            onSelectOrder: { target in
                model.markAsOrder(messageID: message.id, targetOrder: target)
            }
        )
        Divider()
        if model.canArchive {
            Button("Archive") { model.remove(id: message.id, .archive) }
        }
        if model.canTrash {
            Button(model.isRemovedFolder ? "Delete Kept Copy" : "Move to Trash") { model.remove(id: message.id, .trash) }
        }
        if !destinations.isEmpty {
            Menu("Move to") {
                ForEach(destinations) { destination in
                    Button(destination.title) { model.remove(id: message.id, .move(destination.name)) }
                }
            }
        }
    }
}

/// Apple Mail–style row: the newest message's sender, date and subject, with a count badge that expands the
/// conversation in place.
struct MessageRow: View {
    let row: ConversationRow
    let showsRecipients: Bool
    let isExpanded: Bool
    let tagColor: (String) -> TagColor?
    var accountLabel: String?
    var folderLabel: String? = nil
    var onToggleStar: (() -> Void)? = nil
    let toggle: () -> Void
    @State private var isHovered = false

    private var message: MailSummary { row.latest }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(row.isUnread ? Color.accentColor : Color.clear)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(correspondent)
                        .fontWeight(row.isUnread ? .semibold : .regular)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let onToggleStar {
                        Button(action: onToggleStar) {
                            Image(systemName: row.isStarred ? "star.fill" : "star")
                                .font(.caption)
                                .foregroundStyle(row.isStarred ? .yellow : .secondary)
                        }
                        .buttonStyle(.plain)
                        .opacity(row.isStarred || isHovered ? 1 : 0)
                        .help(row.isStarred ? "Remove Star" : "Star")
                    } else if row.isStarred {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(.yellow)
                    }
                    Text(MailDisplayFormat.listDate(message.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(message.subject.isEmpty ? "(no subject)" : message.subject)
                        .font(.callout)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if row.count > 1 {
                        countBadge
                    }
                }
                if !snippet.isEmpty {
                    Text(snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if accountLabel != nil || folderLabel != nil || !row.tags.isEmpty {
                    HStack(spacing: 6) {
                        if !row.tags.isEmpty {
                            TagChips(names: row.tags, color: tagColor)
                                .layoutPriority(1)
                        }
                        if let accountLabel {
                            Text(accountLabel)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 120, alignment: .leading)
                        }
                        if let folderLabel {
                            Text(folderLabel)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.top, 1)
                }
            }
        }
        .padding(.vertical, 3)
        .onHover { isHovered = $0 }
    }

    private var countBadge: some View {
        Button(action: toggle) {
            HStack(spacing: 2) {
                Text("\(row.count)")
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(isExpanded ? "Hide the messages in this conversation" : "Show the \(row.count) messages in this conversation")
        .accessibilityLabel("\(row.count) messages")
    }

    private var correspondent: String {
        showsRecipients ? row.displayRecipients : row.displayFrom
    }

    private var snippet: String {
        row.displaySnippet
    }
}

/// One message under an expanded conversation row; mail filed elsewhere (e.g. your reply in Sent) names its folder.
struct ConversationChildRow: View {
    let message: MailSummary
    let folder: String
    let ownAddress: String?
    var onToggleStar: (() -> Void)? = nil
    @State private var isHovered = false

    var body: some View {
        let sender = MailDisplayFormat.address(message.from)
        let isOwn = sender.email.caseInsensitiveCompare(ownAddress ?? "") == .orderedSame
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle()
                .fill(message.isUnread ? Color.accentColor : Color.clear)
                .frame(width: 6, height: 6)
            Text(isOwn ? "Me" : sender.name)
                .fontWeight(message.isUnread ? .semibold : .regular)
                .lineLimit(1)
            if let mailbox = message.mailbox, mailbox.caseInsensitiveCompare(folder) != .orderedSame {
                Text(ReaderFolders.title(for: mailbox))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if let onToggleStar {
                Button(action: onToggleStar) {
                    Image(systemName: message.isStarred ? "star.fill" : "star")
                        .font(.caption2)
                        .foregroundStyle(message.isStarred ? .yellow : .secondary)
                }
                .buttonStyle(.plain)
                .opacity(message.isStarred || isHovered ? 1 : 0)
            } else if message.isStarred {
                Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundStyle(.yellow)
            }
            Text(MailDisplayFormat.listDate(message.date))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.leading, 22)
        .padding(.vertical, 1)
        .onHover { isHovered = $0 }
    }
}

@MainActor
final class MessageFindController: ObservableObject {
    @Published var isPresented = false
    @Published var query = ""
    @Published var matchCase = false
    @Published var matchCount = 0
    @Published var currentMatch = 0
    @Published var stepToken = 0
    @Published var focusToken = 0
    private(set) var stepForward = true
    private var countsByMessage: [String: Int] = [:]

    func open() {
        isPresented = true
        focusToken += 1
    }

    func close() {
        isPresented = false
        query = ""
        matchCount = 0
        currentMatch = 0
        countsByMessage = [:]
    }

    func next() {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        stepForward = true
        stepToken += 1
    }

    func previous() {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        stepForward = false
        stepToken += 1
    }

    func reportSingle(total: Int, current: Int) {
        matchCount = total
        currentMatch = current
    }

    func reportStacked(messageID: String, total: Int) {
        countsByMessage[messageID] = total
        matchCount = countsByMessage.values.reduce(0, +)
        currentMatch = matchCount > 0 ? 1 : 0
    }

    func resetCounts() {
        matchCount = 0
        currentMatch = 0
        countsByMessage = [:]
    }
}

private struct InMessageFindBar: View {
    @ObservedObject var controller: MessageFindController
    let stacked: Bool
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Find in message…", text: $controller.query)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($isFocused)
                    .onSubmit { controller.next() }
                    .onExitCommand { controller.close() }
                if !controller.query.isEmpty {
                    Text(statusText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(controller.matchCount == 0 ? .orange : .secondary)
                    Button {
                        controller.query = ""
                        controller.resetCounts()
                        isFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.14), lineWidth: 1))
            .frame(maxWidth: 320)

            Button {
                controller.matchCase.toggle()
            } label: {
                Text("Aa")
                    .font(.caption.weight(controller.matchCase ? .semibold : .regular))
                    .foregroundStyle(controller.matchCase ? .white : .primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        controller.matchCase ? Color.accentColor : Color.secondary.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 5)
                    )
            }
            .buttonStyle(.plain)
            .help(controller.matchCase ? "Matching case (click to ignore case)" : "Match case")

            if !stacked {
                HStack(spacing: 2) {
                    Button {
                        controller.previous()
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.matchCount == 0)
                    .keyboardShortcut("g", modifiers: [.shift, .command])
                    .help("Previous match (⇧⌘G)")

                    Button {
                        controller.next()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.matchCount == 0)
                    .keyboardShortcut("g", modifiers: .command)
                    .help("Next match (⌘G)")
                }
            }

            Spacer()

            Button("Done") {
                controller.close()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut(.escape, modifiers: [])
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
        .onAppear { focusField() }
        .onChange(of: controller.focusToken) { _, _ in focusField() }
    }

    private var statusText: String {
        if controller.matchCount == 0 { return "No matches" }
        if stacked { return "\(controller.matchCount) match\(controller.matchCount == 1 ? "" : "es")" }
        return "\(controller.currentMatch) of \(controller.matchCount)"
    }

    private func focusField() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            isFocused = true
        }
    }
}

struct MessageReadingPane: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: MailboxReaderModel
    var hideScrollIndicators: Bool = false
    @StateObject private var findController = MessageFindController()
    @State private var hostWindowNumber: Int?

    private var hasMessageContent: Bool {
        (model.showsConversation && model.conversation.count > 1) || model.openMessage != nil
    }

    private var isStacked: Bool {
        model.showsConversation && model.conversation.count > 1
    }

    var body: some View {
        Color.clear
            .overlay {
                VStack(spacing: 0) {
                    if findController.isPresented && hasMessageContent {
                        InMessageFindBar(controller: findController, stacked: isStacked)
                        Divider()
                    }
                    content
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                }
                .clipped()
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .background(MessageReadingPaneMarker(onWindowNumber: { hostWindowNumber = $0 }))
        .onChange(of: appState.inMessageFindRequest) { _, _ in
            let targetWindow = appState.inMessageFindWindowNumber
            if hasMessageContent, targetWindow == nil || targetWindow == hostWindowNumber {
                findController.open()
            }
        }
        .onChange(of: model.selectedID) { _, _ in
            findController.resetCounts()
        }
        .onChange(of: findController.query) { _, newValue in
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                findController.resetCounts()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if isStacked {
            StackedConversationView(
                model: model,
                findController: findController,
                hideScrollIndicators: hideScrollIndicators
            )
        } else if let message = model.openMessage {
            MessageDetail(
                message: message,
                model: model,
                findController: findController,
                hideScrollIndicators: hideScrollIndicators
            )
                .opacity(model.isLoadingSlowly ? 0.35 : 1)
                .overlay {
                    if model.isLoadingSlowly {
                        ProgressView()
                    }
                }
                .animation(.easeInOut(duration: 0.15), value: model.isLoadingSlowly)
        } else if model.isLoadingMessage {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = model.messageError {
            ContentUnavailableView("Couldn’t open this message", systemImage: "exclamationmark.triangle", description: Text(error))
        } else {
            ContentUnavailableView("No Message Selected", systemImage: "envelope")
        }
    }
}

/// Apple Mail–style conversation: every message on its own sheet, newest at the top, in one scroll.
private struct StackedConversationView: View {
    @ObservedObject var model: MailboxReaderModel
    @ObservedObject var findController: MessageFindController
    var hideScrollIndicators: Bool = false
    @State private var showsAll = false

    private static let initialCount = 10

    var body: some View {
        let newestFirst = Array(model.conversation.reversed())
        let shown = showsAll ? newestFirst : Array(newestFirst.prefix(Self.initialCount))
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(shown) { summary in
                        Group {
                            if let message = model.conversationBodies[summary.id] {
                                MessageDetail(
                                    message: message,
                                    model: model,
                                    findController: findController,
                                    stacked: true,
                                    hideScrollIndicators: hideScrollIndicators
                                )
                            } else {
                                loadingSheet(summary)
                            }
                        }
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8).stroke(
                                summary.id == model.focusedMessageID ? Color.accentColor : Color.primary.opacity(0.08),
                                lineWidth: summary.id == model.focusedMessageID ? 2 : 1
                            )
                        )
                        .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
                        .id(summary.id)
                        .onAppear { model.loadConversationBody(summary.id) }
                    }
                    if shown.count < newestFirst.count {
                        Button("Show \(newestFirst.count - shown.count) Earlier Messages") { showsAll = true }
                            .buttonStyle(.link)
                            .padding(.vertical, 4)
                    }
                }
                .padding(12)
            }
            .scrollIndicators(hideScrollIndicators ? .hidden : .automatic)
            .background(Color(nsColor: .underPageBackgroundColor))
            .onChange(of: model.conversation.first?.id) { _, _ in showsAll = false }
            .onChange(of: model.focusedMessageID) { _, _ in focus(proxy) }
            .onAppear { focus(proxy) }
        }
    }

    /// Brings the linked message's sheet to the top; scrolls again once the bodies above it have sized themselves.
    private func focus(_ proxy: ScrollViewProxy) {
        guard let id = model.focusedMessageID else { return }
        let newestFirst = model.conversation.reversed().map(\.id)
        if let index = newestFirst.firstIndex(of: id), index >= Self.initialCount { showsAll = true }
        Task { @MainActor in
            for delay: UInt64 in [50_000_000, 700_000_000] {
                try? await Task.sleep(nanoseconds: delay)
                guard model.focusedMessageID == id else { return }
                proxy.scrollTo(id, anchor: .top)
            }
        }
    }

    private func loadingSheet(_ summary: MailSummary) -> some View {
        let sender = MailDisplayFormat.address(summary.from)
        return HStack(alignment: .top, spacing: 10) {
            SenderAvatar(name: sender.name, email: sender.email)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(sender.name).fontWeight(.semibold).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(summary.date?.formatted(date: .abbreviated, time: .shortened) ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(MailDisplayFormat.preview(snippet: summary.snippet, subject: summary.subject))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            ProgressView().controlSize(.small)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MessageDetail: View {
    let message: MailMessage
    @ObservedObject var model: MailboxReaderModel
    @ObservedObject var findController: MessageFindController
    /// One sheet in the conversation view: the subject moves under the sender and the body grows to fit instead of scrolling.
    var stacked = false
    var hideScrollIndicators = false
    @State private var linkCopied = false
    @State private var bodyHeight: CGFloat = 80
    @State private var showsQuoted = false
    @State private var metaInfo: MessageMetaInfo?
    @State private var showMetaPopover = false

    var body: some View {
        let allowRemote = model.allowsRemoteContent(for: message)
        let activeFindQuery = findController.isPresented ? findController.query : ""
        VStack(spacing: 0) {
            header
                .padding(stacked ? 14 : 16)
            if !allowRemote, let html = message.bodyHTML, MailBodyDocument.hasRemoteContent(html, messageID: message.id) {
                remoteContentBanner
            }
            MessageTrackingBanner(message: message)
            Divider()
            if stacked {
                let quoted = MailBodyDocument.hasQuotedHistory(message)
                let hidingQuotes = !showsQuoted
                MailHTMLView(
                    html: MailBodyDocument.html(
                        for: message,
                        allowRemoteContent: allowRemote,
                        hidingQuotes: hidingQuotes,
                        hideScrollbars: hideScrollIndicators
                    ),
                    allowRemoteContent: allowRemote,
                    contentKey: MailBodyDocument.cacheKey(
                        for: message,
                        allowRemoteContent: allowRemote,
                        hidingQuotes: hidingQuotes,
                        hideScrollbars: hideScrollIndicators
                    ),
                    onContentHeight: { bodyHeight = max($0, 40) },
                    findQuery: activeFindQuery,
                    findMatchCase: findController.matchCase,
                    findStepToken: findController.stepToken,
                    findStepForward: findController.stepForward,
                    onFindResult: { total, _ in
                        findController.reportStacked(messageID: message.id, total: total)
                    }
                )
                .frame(height: bodyHeight)
                if quoted {
                    quotedToggle
                }
            } else {
                MailHTMLView(
                    html: MailBodyDocument.html(
                        for: message,
                        allowRemoteContent: allowRemote,
                        hideScrollbars: hideScrollIndicators
                    ),
                    allowRemoteContent: allowRemote,
                    contentKey: MailBodyDocument.cacheKey(
                        for: message,
                        allowRemoteContent: allowRemote,
                        hideScrollbars: hideScrollIndicators
                    ),
                    findQuery: activeFindQuery,
                    findMatchCase: findController.matchCase,
                    findStepToken: findController.stepToken,
                    findStepForward: findController.stepForward,
                    onFindResult: { total, current in
                        findController.reportSingle(total: total, current: current)
                    }
                )
            }
            if !message.attachments.isEmpty {
                Divider()
                AttachmentStrip(message: message, model: model)
            }
        }
        .task(id: message.id) {
            let msg = message
            let loaded = await Task.detached(priority: .utility) {
                MailboxCacheStore.shared.messageMetaInfo(accountID: msg.accountID, message: msg)
            }.value
            if !Task.isCancelled {
                metaInfo = loaded
            }
        }
    }

    private var header: some View {
        let sender = MailDisplayFormat.address(message.from)
        return VStack(alignment: .leading, spacing: 10) {
            if !stacked {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(message.subject.isEmpty ? "(no subject)" : message.subject)
                        .font(.title2.weight(.semibold))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    MarkAsOrderHeaderMenu(accountID: message.accountID, messageID: message.id)
                    metaInfoButton
                    copyLinkButton
                }
            }
            HStack(alignment: .top, spacing: 10) {
                SenderAvatar(name: sender.name, email: sender.email)
                VStack(alignment: .leading, spacing: 2) {
                    senderLines(sender)
                    if stacked {
                        Text(message.subject.isEmpty ? "(no subject)" : message.subject)
                            .font(.callout)
                            .lineLimit(2)
                    }
                    if !message.to.isEmpty {
                        recipientLine("To", message.to)
                    }
                    if !message.cc.isEmpty {
                        recipientLine("Cc", message.cc)
                    }
                    let tags = model.tags(of: message.id)
                    if !tags.isEmpty {
                        TagChips(names: tags, color: model.tagColor, limit: 8)
                            .padding(.top, 2)
                    }
                    if let metaInfo {
                        MessageMetaSummaryBar(meta: metaInfo) {
                            showMetaPopover = true
                        }
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                if stacked {
                    MarkAsOrderHeaderMenu(accountID: message.accountID, messageID: message.id)
                    metaInfoButton
                    copyLinkButton
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metaInfoButton: some View {
        Button {
            showMetaPopover.toggle()
        } label: {
            Label("Message Details", systemImage: "info.circle")
                .labelStyle(.iconOnly)
                .frame(width: 16, height: 16)
        }
        .buttonStyle(.borderless)
        .help("Show message metadata, storage info, authentication, and raw headers")
        .accessibilityLabel("Show message details")
        .popover(isPresented: $showMetaPopover, arrowEdge: .top) {
            MessageMetaPopover(
                message: message,
                meta: metaInfo ?? MessageMetaInfo(messageID: message.id, accountID: message.accountID)
            )
        }
    }

    private var copyLinkButton: some View {
        Button {
            model.copyLink(id: message.id)
            linkCopied = true
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                linkCopied = false
            }
        } label: {
            Label(linkCopied ? "Copied" : "Copy Link", systemImage: linkCopied ? "checkmark" : "link")
                .labelStyle(.iconOnly)
                .frame(width: 16, height: 16)
        }
        .buttonStyle(.borderless)
        .help("Copy a mailmcp:// link that opens this message")
        .accessibilityLabel(linkCopied ? "Link copied" : "Copy link to this message")
    }

    /// Widest layout that fits: name, address and date on one line; then the date beside the name; then one line each, with the address truncating first.
    private func senderLines(_ sender: (name: String, email: String)) -> some View {
        let showsEmail = sender.name != sender.email
        let name = Text(sender.name).fontWeight(.semibold)
        let email = Text(sender.email).foregroundStyle(.secondary)
        let date = Text(message.date?.formatted(date: .abbreviated, time: .shortened) ?? "")
            .font(.caption)
            .foregroundStyle(.secondary)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                name
                if showsEmail { email }
                Spacer(minLength: 8)
                date
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    name
                    Spacer(minLength: 8)
                    date
                }
                if showsEmail { email.lineLimit(1).truncationMode(.middle) }
            }
            VStack(alignment: .leading, spacing: 2) {
                name.lineLimit(1)
                if showsEmail { email.lineLimit(1).truncationMode(.middle) }
                date
            }
        }
        .help(showsEmail ? "\(sender.name) <\(sender.email)>" : sender.email)
    }

    private func recipientLine(_ label: String, _ addresses: [String]) -> some View {
        Text("\(label): " + addresses.map { MailDisplayFormat.address($0).name }.joined(separator: ", "))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .help(addresses.joined(separator: ", "))
    }

    /// Earlier messages quoted in a reply stay folded away, since the conversation shows them as their own sheets.
    private var quotedToggle: some View {
        Button {
            showsQuoted.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "ellipsis")
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                Text(showsQuoted ? "Hide Quoted Text" : "Show Quoted Text")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(showsQuoted ? "Hide the earlier messages quoted in this reply" : "Show the earlier messages quoted in this reply")
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var remoteContentBanner: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                remoteContentNotice
                    .frame(minWidth: 220, idealWidth: 300, maxWidth: .infinity, alignment: .leading)
                remoteContentButtons
            }
            VStack(alignment: .leading, spacing: 6) {
                remoteContentNotice
                HStack(spacing: 8) {
                    remoteContentButtons
                }
                .padding(.leading, 24)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yellow.opacity(0.12))
    }

    private var remoteContentNotice: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "eye.slash")
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text("Remote images are blocked so the sender can’t tell when you open this message.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var remoteContentButtons: some View {
        Button("Load Images") { model.loadRemoteContent(for: message) }
            .controlSize(.small)
            .fixedSize()
        Button("Always from Sender") { model.trustSender(of: message) }
            .controlSize(.small)
            .fixedSize()
            .help("Always load remote images from \(MailDisplayFormat.address(message.from).email)")
    }
}

/// Twitter-style "new posts" pill: avatars of the newest senders plus a count.
private struct NewMailPill: View {
    let messages: [MailSummary]
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                HStack(spacing: -7) {
                    ForEach(Array(messages.prefix(3).enumerated()), id: \.offset) { _, message in
                        let sender = MailDisplayFormat.address(message.from)
                        SenderAvatar(name: sender.name, email: sender.email, size: 22)
                            .overlay(Circle().stroke(Color.accentColor, lineWidth: 2))
                    }
                }
                Text("↑ \(messages.count) new message\(messages.count == 1 ? "" : "s")")
                    .font(.callout.weight(.semibold))
            }
            .padding(.leading, 5)
            .padding(.trailing, 12)
            .padding(.vertical, 5)
            .foregroundStyle(.white)
            .background(Color.accentColor, in: Capsule())
            .shadow(color: .black.opacity(0.25), radius: 7, y: 3)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Show new messages")
        .accessibilityLabel("Show \(messages.count) new message\(messages.count == 1 ? "" : "s")")
    }
}

/// Neutral, non-interactive pill for sync progress.
private struct StatusPill: View {
    let text: String

    var body: some View {
        HStack(spacing: 7) {
            ProgressView().controlSize(.mini)
            Text(text)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .combine)
    }
}

private struct SenderAvatar: View {
    let name: String
    let email: String
    var size: CGFloat = 34

    var body: some View {
        Text(MailDisplayFormat.initials(name))
            .font(.system(size: size * 0.38, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(color.gradient))
    }

    private var color: Color {
        let palette: [Color] = [.blue, .teal, .green, .orange, .pink, .purple, .indigo, .brown]
        let sum = email.lowercased().unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[sum % palette.count]
    }
}
