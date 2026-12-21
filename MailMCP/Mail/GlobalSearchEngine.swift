import Foundation

// MARK: - Search Criteria & Saved/Recent Persistence

enum GlobalSearchDateMode: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case any = "Any time"
    case week = "Past 7 days"
    case month = "Past 30 days"
    case year = "Past year"
    case custom = "Custom range…"

    var id: String { rawValue }
}

enum GlobalSearchJunkScope: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case exclude = "Exclude Spam & Trash"
    case include = "Include Spam & Trash"
    case only = "Only Spam & Trash"

    var id: String { rawValue }

    var pillTitle: String {
        switch self {
        case .exclude: return "Spam & Trash"
        case .include: return "+Spam & Trash"
        case .only: return "Spam & Trash Only"
        }
    }

    var systemImage: String { "trash" }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        if let match = Self(rawValue: raw) {
            self = match
        } else if raw == "Spam Only" || raw == "Trash Only" {
            self = .only
        } else {
            self = .exclude
        }
    }
}

struct GlobalSearchCriteria: Codable, Equatable, Hashable, Sendable {
    var query: String = ""
    /// `nil` searches across every unlocked account; non-nil restricts results to that account.
    var selectedAccountID: UUID? = nil
    /// Per-account folder subset override. Absent key means all folders of that account; empty set excludes that account.
    var accountFolders: [UUID: Set<String>] = [:]

    var unreadOnly: Bool = false
    var hasAttachmentOnly: Bool = false
    var starredOnly: Bool = false
    var sentOnly: Bool = false
    var junkScope: GlobalSearchJunkScope = .exclude

    var dateMode: GlobalSearchDateMode = .any
    var useCustomFrom: Bool = true
    var customFrom: Date = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
    var useCustomTo: Bool = true
    var customTo: Date = Date()

    var selectedTag: String? = nil

    /// Backwards-compatible convenience accessor.
    var includeSpamTrash: Bool {
        get { junkScope == .include }
        set { junkScope = newValue ? .include : .exclude }
    }

    init(
        query: String = "",
        selectedAccountID: UUID? = nil,
        accountFolders: [UUID: Set<String>] = [:],
        unreadOnly: Bool = false,
        hasAttachmentOnly: Bool = false,
        starredOnly: Bool = false,
        sentOnly: Bool = false,
        junkScope: GlobalSearchJunkScope = .exclude,
        dateMode: GlobalSearchDateMode = .any,
        useCustomFrom: Bool = true,
        customFrom: Date = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date(),
        useCustomTo: Bool = true,
        customTo: Date = Date(),
        selectedTag: String? = nil
    ) {
        self.query = query
        self.selectedAccountID = selectedAccountID
        self.accountFolders = accountFolders
        self.unreadOnly = unreadOnly
        self.hasAttachmentOnly = hasAttachmentOnly
        self.starredOnly = starredOnly
        self.sentOnly = sentOnly
        self.junkScope = junkScope
        self.dateMode = dateMode
        self.useCustomFrom = useCustomFrom
        self.customFrom = customFrom
        self.useCustomTo = useCustomTo
        self.customTo = customTo
        self.selectedTag = selectedTag
    }

    private enum CodingKeys: String, CodingKey {
        case query, selectedAccountID, accountFolders
        case unreadOnly, hasAttachmentOnly, starredOnly, sentOnly
        case junkScope, includeSpamTrash
        case dateMode, useCustomFrom, customFrom, useCustomTo, customTo
        case selectedTag
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        query = try c.decodeIfPresent(String.self, forKey: .query) ?? ""
        selectedAccountID = try c.decodeIfPresent(UUID.self, forKey: .selectedAccountID)
        accountFolders = try c.decodeIfPresent([UUID: Set<String>].self, forKey: .accountFolders) ?? [:]
        unreadOnly = try c.decodeIfPresent(Bool.self, forKey: .unreadOnly) ?? false
        hasAttachmentOnly = try c.decodeIfPresent(Bool.self, forKey: .hasAttachmentOnly) ?? false
        starredOnly = try c.decodeIfPresent(Bool.self, forKey: .starredOnly) ?? false
        sentOnly = try c.decodeIfPresent(Bool.self, forKey: .sentOnly) ?? false
        if let scope = try c.decodeIfPresent(GlobalSearchJunkScope.self, forKey: .junkScope) {
            junkScope = scope
        } else if let legacyInclude = try c.decodeIfPresent(Bool.self, forKey: .includeSpamTrash), legacyInclude {
            junkScope = .include
        } else {
            junkScope = .exclude
        }
        dateMode = try c.decodeIfPresent(GlobalSearchDateMode.self, forKey: .dateMode) ?? .any
        useCustomFrom = try c.decodeIfPresent(Bool.self, forKey: .useCustomFrom) ?? true
        customFrom = try c.decodeIfPresent(Date.self, forKey: .customFrom) ?? (Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date())
        useCustomTo = try c.decodeIfPresent(Bool.self, forKey: .useCustomTo) ?? true
        customTo = try c.decodeIfPresent(Date.self, forKey: .customTo) ?? Date()
        selectedTag = try c.decodeIfPresent(String.self, forKey: .selectedTag)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(query, forKey: .query)
        try c.encodeIfPresent(selectedAccountID, forKey: .selectedAccountID)
        try c.encode(accountFolders, forKey: .accountFolders)
        try c.encode(unreadOnly, forKey: .unreadOnly)
        try c.encode(hasAttachmentOnly, forKey: .hasAttachmentOnly)
        try c.encode(starredOnly, forKey: .starredOnly)
        try c.encode(sentOnly, forKey: .sentOnly)
        try c.encode(junkScope, forKey: .junkScope)
        try c.encode(dateMode, forKey: .dateMode)
        try c.encode(useCustomFrom, forKey: .useCustomFrom)
        try c.encode(customFrom, forKey: .customFrom)
        try c.encode(useCustomTo, forKey: .useCustomTo)
        try c.encode(customTo, forKey: .customTo)
        try c.encodeIfPresent(selectedTag, forKey: .selectedTag)
    }

    var hasActiveFilters: Bool {
        selectedAccountID != nil
            || !accountFolders.isEmpty
            || unreadOnly
            || hasAttachmentOnly
            || starredOnly
            || sentOnly
            || junkScope != .exclude
            || dateMode != .any
            || selectedTag != nil
    }

    var isEmpty: Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasActiveFilters
    }

    func resolvedDateBounds(now: Date = Date(), calendar: Calendar = .current) -> (after: Date?, before: Date?) {
        switch dateMode {
        case .any:
            return (nil, nil)
        case .week:
            return (calendar.date(byAdding: .day, value: -7, to: now), nil)
        case .month:
            return (calendar.date(byAdding: .day, value: -30, to: now), nil)
        case .year:
            return (calendar.date(byAdding: .year, value: -1, to: now), nil)
        case .custom:
            let after = useCustomFrom ? calendar.startOfDay(for: customFrom) : nil
            let before: Date? = useCustomTo
                ? calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: customTo))
                : nil
            return (after, before)
        }
    }

    func normalizedForComparison(calendar: Calendar = .current) -> GlobalSearchCriteria {
        var copy = self
        copy.query = copy.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.dateMode != .custom {
            copy.useCustomFrom = false
            copy.useCustomTo = false
            copy.customFrom = .distantPast
            copy.customTo = .distantPast
        } else {
            copy.customFrom = copy.useCustomFrom ? calendar.startOfDay(for: copy.customFrom) : .distantPast
            copy.customTo = copy.useCustomTo ? calendar.startOfDay(for: copy.customTo) : .distantPast
        }
        return copy
    }

    func filterSummaryChips(accountNames: [UUID: String], folderCounts: [UUID: Int] = [:]) -> [String] {
        var chips: [String] = []
        if let accID = selectedAccountID, let name = accountNames[accID] {
            if let subset = accountFolders[accID] {
                if let total = folderCounts[accID], total > 0 {
                    chips.append("\(name) (\(subset.count)/\(total))")
                } else {
                    chips.append("\(name) (\(subset.count))")
                }
            } else {
                chips.append(name)
            }
        } else if !accountFolders.isEmpty {
            let sortedIDs = accountFolders.keys.sorted { (accountNames[$0] ?? "") < (accountNames[$1] ?? "") }
            for id in sortedIDs {
                guard let subset = accountFolders[id] else { continue }
                let name = accountNames[id] ?? "Account"
                chips.append("\(name): \(subset.count) folder\(subset.count == 1 ? "" : "s")")
            }
        }
        if unreadOnly { chips.append("Unread") }
        if hasAttachmentOnly { chips.append("Attachment") }
        if starredOnly { chips.append("Starred") }
        if sentOnly { chips.append("Sent") }
        switch junkScope {
        case .exclude: break
        case .include: chips.append("+Spam/Trash")
        case .only: chips.append("Spam/Trash Only")
        }
        switch dateMode {
        case .any: break
        case .week: chips.append("7d")
        case .month: chips.append("30d")
        case .year: chips.append("1y")
        case .custom:
            let fmt = Date.FormatStyle().month(.abbreviated).day()
            if useCustomFrom && useCustomTo {
                chips.append("\(customFrom.formatted(fmt))–\(customTo.formatted(fmt))")
            } else if useCustomFrom {
                chips.append("From \(customFrom.formatted(fmt))")
            } else if useCustomTo {
                chips.append("Until \(customTo.formatted(fmt))")
            }
        }
        if let tag = selectedTag { chips.append("Tag: \(tag)") }
        return chips
    }
}

struct SavedSearchEntry: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var customName: String?
    var criteria: GlobalSearchCriteria
    var isPinned: Bool
    var lastUsedAt: Date

    func displayTitle(accountNames: [UUID: String], folderCounts: [UUID: Int] = [:]) -> String {
        if let name = customName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        let q = criteria.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty { return q }
        let chips = criteria.filterSummaryChips(accountNames: accountNames, folderCounts: folderCounts)
        return chips.isEmpty ? "All Mail" : chips.joined(separator: " · ")
    }

    func subtitle(accountNames: [UUID: String], folderCounts: [UUID: Int] = [:]) -> String? {
        let chips = criteria.filterSummaryChips(accountNames: accountNames, folderCounts: folderCounts)
        let q = criteria.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name = customName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            var parts: [String] = []
            if !q.isEmpty { parts.append("\"\(q)\"") }
            parts.append(contentsOf: chips)
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
        if q.isEmpty { return nil }
        return chips.isEmpty ? nil : chips.joined(separator: " · ")
    }
}

/// JSON-backed persistence for Pinned and Recent global searches (stays local on this Mac).
struct SavedSearchStore: Sendable {
    let fileURL: URL
    static let defaultMaxRecents = 12

    init(fileURL: URL = Paths.applicationSupport.appendingPathComponent("saved-searches.json")) {
        self.fileURL = fileURL
    }

    func load() -> [SavedSearchEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([SavedSearchEntry].self, from: data)) ?? []
    }

    func save(_ entries: [SavedSearchEntry]) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    static func record(
        criteria: GlobalSearchCriteria,
        in entries: [SavedSearchEntry],
        pinImmediately: Bool = false,
        maxRecents: Int = defaultMaxRecents,
        now: Date = Date()
    ) -> [SavedSearchEntry] {
        guard !criteria.isEmpty else { return entries }
        var updated = entries
        let norm = criteria.normalizedForComparison()
        if let idx = updated.firstIndex(where: { $0.criteria.normalizedForComparison() == norm }) {
            updated[idx].lastUsedAt = now
            if pinImmediately { updated[idx].isPinned = true }
            return trimRecents(updated, maxRecents: maxRecents)
        }
        let entry = SavedSearchEntry(
            id: UUID(),
            customName: nil,
            criteria: criteria,
            isPinned: pinImmediately,
            lastUsedAt: now
        )
        updated.insert(entry, at: 0)
        return trimRecents(updated, maxRecents: maxRecents)
    }

    static func togglePin(id: UUID, in entries: [SavedSearchEntry]) -> [SavedSearchEntry] {
        var updated = entries
        if let idx = updated.firstIndex(where: { $0.id == id }) {
            updated[idx].isPinned.toggle()
        }
        return updated
    }

    static func rename(id: UUID, newName: String, in entries: [SavedSearchEntry]) -> [SavedSearchEntry] {
        var updated = entries
        if let idx = updated.firstIndex(where: { $0.id == id }) {
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            updated[idx].customName = trimmed.isEmpty ? nil : trimmed
        }
        return updated
    }

    static func delete(id: UUID, in entries: [SavedSearchEntry]) -> [SavedSearchEntry] {
        entries.filter { $0.id != id }
    }

    static func clearRecents(in entries: [SavedSearchEntry]) -> [SavedSearchEntry] {
        entries.filter(\.isPinned)
    }

    private static func trimRecents(_ entries: [SavedSearchEntry], maxRecents: Int) -> [SavedSearchEntry] {
        let recents = entries.filter { !$0.isPinned }.sorted { $0.lastUsedAt > $1.lastUsedAt }
        guard recents.count > maxRecents else { return entries }
        let dropIDs = Set(recents.dropFirst(maxRecents).map(\.id))
        return entries.filter { !dropIDs.contains($0.id) }
    }
}

// MARK: - Search Execution Engine (Pure, Off-Main-Actor Friendly)

struct GlobalSearchAccountInput: Sendable {
    var account: MailAccount
    var freshness: MailboxFreshness
}

struct GlobalSearchHitItem: Identifiable, Equatable, Sendable {
    var summary: MailSummary
    var hasAttachments: Bool
    var position: LocalPagePosition
    /// Precomputed on the background search thread so `SearchHitRow.body` never runs regexes on hover/scroll.
    let displaySender: String
    let displaySnippet: String

    var id: String { "\(summary.accountID.uuidString)|\(summary.id)" }
    var accountID: UUID { summary.accountID }

    init(summary: MailSummary, hasAttachments: Bool, position: LocalPagePosition) {
        self.summary = summary
        self.hasAttachments = hasAttachments
        self.position = position
        self.displaySender = Self.senderDisplayName(from: summary.from)
        self.displaySnippet = Self.previewSnippet(snippet: summary.snippet, subject: summary.subject)
    }

    private static func senderDisplayName(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close {
            let email = trimmed[trimmed.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            let parsed = trimmed[..<open].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            name = parsed.isEmpty ? email : parsed
        } else {
            name = trimmed
        }
        return name.isEmpty ? "(unknown sender)" : name
    }

    private static func previewSnippet(snippet: String, subject: String) -> String {
        let text = MailText.cleanSnippet(snippet)
        let title = subject.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !title.isEmpty,
              let range = text.range(of: title, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) else {
            return text
        }
        let rest = text[range.upperBound...].drop { " -–—:|·.!".contains($0) }
        return rest.count < 3 ? "" : String(rest)
    }
}

struct GlobalSearchAccountFreshness: Identifiable, Equatable, Sendable {
    var id: UUID { accountID }
    var accountID: UUID
    var label: String
    var syncState: String
    var syncOption: String
    var syncedAt: Date?
    var syncIssue: String?
    var complete: Bool
    var bodiesSearchable: Bool
}

struct GlobalSearchResultPage: Sendable {
    var hits: [GlobalSearchHitItem]
    var accountHitCounts: [UUID: Int]
    var totalMatching: Int
    var totalIsExact: Bool
    var hasMore: Bool
    var nextCursor: LocalPagePosition?
    var freshnessDetails: [GlobalSearchAccountFreshness]
}

enum GlobalSearchEngine {
    static let defaultPageSize = 50

    /// Compiles the user's free-text query and quick filters into a `MailQuery` for one account.
    /// When `handledFolderFiltersViaMailboxes` is true, spam/trash/sent folder scoping is applied via direct `m.mailbox IN (...)`
    /// instead of correlated `EXISTS` subqueries, which is 5–10x faster on high-frequency words like "the".
    static func effectiveQuery(
        criteria: GlobalSearchCriteria,
        explicitFoldersForAccount: Set<String>?,
        handledFolderFiltersViaMailboxes: Bool = false
    ) -> MailQuery {
        var parsed = MailQuery.lenient(criteria.query)

        if criteria.unreadOnly {
            parsed.clauses.append([MailQuery.Term(atom: .unread)])
        }
        if criteria.hasAttachmentOnly {
            parsed.clauses.append([MailQuery.Term(atom: .attachment)])
        }
        if criteria.starredOnly {
            parsed.clauses.append([MailQuery.Term(atom: .starred)])
        }
        if let tag = criteria.selectedTag, !tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parsed.clauses.append([MailQuery.Term(atom: .tag(tag))])
        }

        if !handledFolderFiltersViaMailboxes {
            if criteria.sentOnly {
                parsed.clauses.append([MailQuery.Term(atom: .label("sent"))])
            }
            let queryMentionsJunk = parsed.mailboxes.contains {
                let kind = MailboxMatcher.kind(ofName: $0)
                let lower = $0.lowercased()
                return kind == .spam || kind == .trash || lower == "anywhere" || lower == "everywhere"
            }
            let customIncludesJunk = explicitFoldersForAccount?.contains {
                let kind = MailboxMatcher.kind(ofName: $0)
                return kind == .spam || kind == .trash
            } ?? false

            switch criteria.junkScope {
            case .exclude:
                if !queryMentionsJunk && !customIncludesJunk {
                    parsed.clauses.append([MailQuery.Term(atom: .label("spam"), negated: true)])
                    parsed.clauses.append([MailQuery.Term(atom: .label("trash"), negated: true)])
                }
            case .include:
                break
            case .only:
                parsed.clauses.append([MailQuery.Term(atom: .label("spam")), MailQuery.Term(atom: .label("trash"))])
            }
        }

        return parsed
    }

    /// Resolves which cached folder names to search for one account, returning `(mailboxes, handledFolderFilters)`.
    /// `mailboxes == nil` means all folders; `mailboxes == []` means skip this account (0 matches).
    static func resolvedMailboxes(
        accountID: UUID,
        criteria: GlobalSearchCriteria,
        parsedQuery: MailQuery,
        cachedFolders: [CachedFolderRecord]
    ) -> (mailboxes: [String]?, handledFolderFilters: Bool) {
        var allowed: [String]? = nil
        var handledFolderFilters = false

        if let explicit = criteria.accountFolders[accountID] {
            if explicit.isEmpty { return ([], true) }
            allowed = Array(explicit)
        } else if !cachedFolders.isEmpty {
            // Fast path: resolve Spam/Trash/Sent directly against known folder names to avoid per-row EXISTS subqueries.
            let queryMentionsJunk = parsedQuery.mailboxes.contains {
                let kind = MailboxMatcher.kind(ofName: $0)
                let lower = $0.lowercased()
                return kind == .spam || kind == .trash || lower == "anywhere" || lower == "everywhere"
            }
            var candidates = cachedFolders.map(\.name)
            if criteria.sentOnly {
                candidates = candidates.filter { MailboxMatcher.kind(ofName: $0) == .sent }
            }
            switch criteria.junkScope {
            case .exclude:
                if !queryMentionsJunk {
                    candidates = candidates.filter {
                        let k = MailboxMatcher.kind(ofName: $0)
                        return k != .spam && k != .trash
                    }
                }
            case .include:
                break
            case .only:
                candidates = candidates.filter {
                    let k = MailboxMatcher.kind(ofName: $0)
                    return k == .spam || k == .trash
                }
            }
            handledFolderFilters = true
            allowed = candidates
        }

        if let current = allowed, criteria.accountFolders[accountID] != nil {
            // Apply sentOnly / only-junk on top of explicit custom folder subset.
            var filtered = current
            if criteria.sentOnly {
                filtered = filtered.filter { MailboxMatcher.kind(ofName: $0) == .sent }
            }
            switch criteria.junkScope {
            case .exclude, .include:
                break
            case .only:
                filtered = filtered.filter {
                    let k = MailboxMatcher.kind(ofName: $0)
                    return k == .spam || k == .trash
                }
            }
            allowed = filtered
            handledFolderFilters = true
        }

        if !parsedQuery.mailboxes.isEmpty {
            let requested = parsedQuery.mailboxes.joined(separator: ",")
            let hints = cachedFolders.map { FolderHint(name: $0.name, remoteID: $0.remoteID, kind: MailboxKind(rawValue: $0.kind)) }
            let resolved = MailboxMatcher.resolve(MailboxRequest.parse(requested), folders: hints)
                .map(\.name)
                .filter { !$0.isEmpty }
            if resolved.isEmpty { return ([], handledFolderFilters) }
            if let current = allowed {
                let currentLower = Set(current.map { $0.lowercased() })
                let intersected = resolved.filter { currentLower.contains($0.lowercased()) }
                return (intersected, handledFolderFilters)
            }
            allowed = resolved
        }

        return (allowed, handledFolderFilters)
    }

    /// Runs a paginated local search across unlocked accounts.
    /// Pass `includeCounts: false` for fast Stage-1 interactive UI paging (skips expensive `COUNT(DISTINCT ...)` scans),
    /// then call `computeCounts(...)` in Stage 2 to populate exact total & per-account hit badges asynchronously.
    static func search(
        accounts: [GlobalSearchAccountInput],
        criteria: GlobalSearchCriteria,
        cursor: LocalPagePosition? = nil,
        limit: Int = defaultPageSize,
        includeCounts: Bool = true,
        now: Date = Date(),
        store: MailboxCacheStore = .shared,
        shouldCancel: () -> Bool = { false }
    ) -> GlobalSearchResultPage {
        let bounds = criteria.resolvedDateBounds(now: now)
        let pageSize = max(limit, 1)
        let keepCount = pageSize + 1
        var hits: [LocalSearchHit] = []
        var accountCounts: [UUID: Int] = [:]
        var freshnessDetails: [GlobalSearchAccountFreshness] = []
        let parsedRaw = MailQuery.lenient(criteria.query)

        for input in accounts {
            if shouldCancel() || Task.isCancelled { break }
            let account = input.account
            let cachedFolders = store.cachedFolders(accountID: account.id)
            let explicitFolders = criteria.accountFolders[account.id]
            let (mailboxes, handledFolderFilters) = resolvedMailboxes(
                accountID: account.id,
                criteria: criteria,
                parsedQuery: parsedRaw,
                cachedFolders: cachedFolders
            )
            let query = effectiveQuery(
                criteria: criteria,
                explicitFoldersForAccount: explicitFolders,
                handledFolderFiltersViaMailboxes: handledFolderFilters
            )

            let watermark = store.accountWatermark(accountID: account.id)
            let syncedAt = watermark.lastSyncedAt
            let syncedFoldersComplete: Bool = {
                if syncedAt != nil { return input.freshness.syncIssue == nil }
                let mirrorable = cachedFolders.filter { folder in
                    guard folder.selectable, folder.name != MailboxCacheStore.removedFolder else { return false }
                    let kind = MailboxMatcher.kind(ofName: folder.name)
                    return kind != .drafts && folder.name.caseInsensitiveCompare("IMPORTANT") != .orderedSame
                        && !folder.name.lowercased().hasSuffix("/important")
                }
                return !mirrorable.isEmpty && mirrorable.allSatisfy(\.isFullySynced)
            }()
            let label = account.displayName.isEmpty ? account.email : account.displayName
            freshnessDetails.append(GlobalSearchAccountFreshness(
                accountID: account.id,
                label: label,
                syncState: input.freshness.syncState,
                syncOption: input.freshness.syncOption,
                syncedAt: syncedAt,
                syncIssue: input.freshness.syncIssue,
                complete: syncedFoldersComplete,
                bodiesSearchable: input.freshness.bodiesSearchable
            ))

            if let mailboxes, mailboxes.isEmpty {
                accountCounts[account.id] = 0
                continue
            }

            let isIncludedInResults = (criteria.selectedAccountID == nil || criteria.selectedAccountID == account.id)

            if isIncludedInResults {
                let page = store.searchPage(
                    accountID: account.id,
                    mailboxes: mailboxes,
                    query: query,
                    after: bounds.after,
                    before: bounds.before,
                    startingAfter: cursor,
                    limit: keepCount,
                    includeTotal: includeCounts
                )
                if includeCounts || page.hits.count < keepCount {
                    accountCounts[account.id] = page.total
                }
                if !page.hits.isEmpty {
                    hits.append(contentsOf: page.hits)
                    if hits.count > keepCount {
                        hits.sort { $0.position.precedes($1.position) }
                        hits.removeLast(hits.count - keepCount)
                    }
                }
            } else if includeCounts && cursor == nil {
                accountCounts[account.id] = store.searchCount(
                    accountID: account.id,
                    mailboxes: mailboxes,
                    query: query,
                    after: bounds.after,
                    before: bounds.before
                )
            }
        }

        hits.sort { $0.position.precedes($1.position) }
        let pageHits = Array(hits.prefix(pageSize))
        let hasMore = hits.count > pageSize

        let taggedSummaries = store.attachTags(pageHits.map(\.summary))
        var attachmentsByAccount: [UUID: Set<String>] = [:]
        let groupedIDs = Dictionary(grouping: taggedSummaries, by: \.accountID)
        for (accountID, items) in groupedIDs {
            attachmentsByAccount[accountID] = store.messageIDsWithAttachments(accountID: accountID, ids: items.map(\.id))
        }

        let items = zip(pageHits, taggedSummaries).map { hit, summary in
            GlobalSearchHitItem(
                summary: summary,
                hasAttachments: attachmentsByAccount[summary.accountID]?.contains(summary.id) ?? false,
                position: hit.position
            )
        }

        let totalIsExact = includeCounts || (!hasMore && cursor == nil)
        let totalMatching: Int
        if includeCounts {
            if let selected = criteria.selectedAccountID {
                totalMatching = accountCounts[selected] ?? 0
            } else {
                totalMatching = accountCounts.values.reduce(0, +)
            }
        } else {
            totalMatching = items.count
        }

        return GlobalSearchResultPage(
            hits: items,
            accountHitCounts: accountCounts,
            totalMatching: totalMatching,
            totalIsExact: totalIsExact,
            hasMore: hasMore,
            nextCursor: hasMore ? pageHits.last?.position : nil,
            freshnessDetails: freshnessDetails
        )
    }

    /// Stage-2 exact per-account hit counts, cancellable between accounts.
    static func computeCounts(
        accounts: [GlobalSearchAccountInput],
        criteria: GlobalSearchCriteria,
        now: Date = Date(),
        store: MailboxCacheStore = .shared,
        shouldCancel: () -> Bool = { false }
    ) -> (accountHitCounts: [UUID: Int], totalMatching: Int)? {
        let bounds = criteria.resolvedDateBounds(now: now)
        let parsedRaw = MailQuery.lenient(criteria.query)
        var counts: [UUID: Int] = [:]

        for input in accounts {
            if shouldCancel() || Task.isCancelled { return nil }
            let account = input.account
            let cachedFolders = store.cachedFolders(accountID: account.id)
            let explicitFolders = criteria.accountFolders[account.id]
            let (mailboxes, handledFolderFilters) = resolvedMailboxes(
                accountID: account.id,
                criteria: criteria,
                parsedQuery: parsedRaw,
                cachedFolders: cachedFolders
            )
            if let mailboxes, mailboxes.isEmpty {
                counts[account.id] = 0
                continue
            }
            let query = effectiveQuery(
                criteria: criteria,
                explicitFoldersForAccount: explicitFolders,
                handledFolderFiltersViaMailboxes: handledFolderFilters
            )
            counts[account.id] = store.searchCount(
                accountID: account.id,
                mailboxes: mailboxes,
                query: query,
                after: bounds.after,
                before: bounds.before
            )
        }

        if shouldCancel() || Task.isCancelled { return nil }
        let total: Int
        if let selected = criteria.selectedAccountID {
            total = counts[selected] ?? 0
        } else {
            total = counts.values.reduce(0, +)
        }
        return (counts, total)
    }
}
