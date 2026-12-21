import Combine
import SwiftUI

enum GlobalSearchTab: String, CaseIterable, Identifiable {
    case filters = "Accounts"
    case saved = "Saved"
    var id: String { rawValue }
}

/// Thread-safe generation counter so background search workers stop immediately when a newer query starts.
private final class SearchCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: Int = 0

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    @discardableResult
    func advance() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        return generation
    }

    func isCurrent(_ value: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == value
    }
}

/// Manages cross-account local search, saved/recent snapshots, and lazy per-account reader hosts.
@MainActor
final class GlobalSearchModel: ObservableObject {
    @Published var criteria = GlobalSearchCriteria()
    @Published var middleTab: GlobalSearchTab = .filters
    @Published private(set) var hits: [GlobalSearchHitItem] = []
    @Published private(set) var accountHitCounts: [UUID: Int] = [:]
    @Published private(set) var totalMatching: Int = 0
    @Published private(set) var totalIsExact: Bool = true
    @Published private(set) var hasMore: Bool = false
    @Published private(set) var isSearching: Bool = false
    @Published private(set) var isLoadingMore: Bool = false
    @Published private(set) var freshnessDetails: [GlobalSearchAccountFreshness] = []
    @Published private(set) var allTags: [TagSummary] = []
    @Published private(set) var savedEntries: [SavedSearchEntry] = []
    @Published var selectedHitID: String?
    @Published var renamingEntry: SavedSearchEntry?
    @Published var toastMessage: String?

    /// Fallback reader host when no hit is selected.
    let idleReader = MailboxReaderModel(accountID: UUID(), folder: "", tag: nil, isSearchHost: true)

    private weak var appState: AppState?
    private let savedStore: SavedSearchStore
    private var readerHosts: [UUID: MailboxReaderModel] = [:]
    private var readerObservers: [UUID: AnyCancellable] = [:]
    private var nextCursor: LocalPagePosition?
    private var searchTask: Task<Void, Never>?
    private var countTask: Task<Void, Never>?
    private var moreTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var cacheDebounceTask: Task<Void, Never>?
    private var tagsTask: Task<Void, Never>?
    private var hasStarted = false
    private let cancelToken = SearchCancelBox()
    private static let searchQueue = DispatchQueue(label: "com.mailmcp.global-search", qos: .userInitiated, attributes: .concurrent)

    init(savedStore: SavedSearchStore = SavedSearchStore()) {
        self.savedStore = savedStore
        self.savedEntries = savedStore.load()
    }

    var pinnedSearches: [SavedSearchEntry] {
        savedEntries.filter(\.isPinned)
    }

    var recentSearches: [SavedSearchEntry] {
        savedEntries.filter { !$0.isPinned }.sorted { $0.lastUsedAt > $1.lastUsedAt }
    }

    var allAccountsTotalHits: Int {
        accountHitCounts.values.reduce(0, +)
    }

    var selectedHit: GlobalSearchHitItem? {
        guard let id = selectedHitID else { return nil }
        return hits.first { $0.id == id }
    }

    var activeReader: MailboxReaderModel {
        guard let hit = selectedHit, let host = readerHosts[hit.accountID] else { return idleReader }
        return host
    }

    var alertingReader: MailboxReaderModel {
        readerHosts.values.first { $0.actionError != nil || $0.newTagRequest != nil } ?? activeReader
    }

    func start(appState: AppState) {
        self.appState = appState
        refreshTags()
        if !hasStarted {
            hasStarted = true
            runSearch(debounced: false)
        }
    }

    func stop() {
        cancelToken.advance()
        searchTask?.cancel()
        countTask?.cancel()
        moreTask?.cancel()
        toastTask?.cancel()
        cacheDebounceTask?.cancel()
        tagsTask?.cancel()
        for host in readerHosts.values { host.stop() }
    }

    func cacheDidChange() {
        cacheDebounceTask?.cancel()
        cacheDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            self.refreshTags()
            for host in self.readerHosts.values { host.cacheDidChange() }
            self.runSearch(debounced: false, preserveSelection: true)
        }
    }

    func refreshTags() {
        tagsTask?.cancel()
        tagsTask = Task { [weak self] in
            let loaded = await Self.runBackgroundRead {
                MailboxCacheStore.shared.tagList().filter { $0.messages + $0.conversations > 0 }
            }
            guard !Task.isCancelled, let self else { return }
            if loaded != self.allTags {
                self.allTags = loaded
            }
        }
    }

    func tagColor(_ name: String) -> TagColor? {
        allTags.first { $0.id == TagName.key(name) }?.color
    }

    // MARK: - Search Execution

    func queryChanged() {
        runSearch(debounced: true)
    }

    func filtersChanged() {
        runSearch(debounced: false)
    }

    func resetFilters() {
        let q = criteria.query
        criteria = GlobalSearchCriteria(query: q)
        runSearch(debounced: false)
    }

    func clearAll() {
        criteria = GlobalSearchCriteria()
        runSearch(debounced: false)
    }

    func appendSyntaxToken(_ token: String) {
        let trimmed = criteria.query.trimmingCharacters(in: .whitespaces)
        criteria.query = trimmed.isEmpty ? token : (trimmed + " " + token)
        runSearch(debounced: true)
    }

    private func unlockedAccounts() -> [MailAccount] {
        appState?.unlockedVaults.flatMap(\.accounts) ?? []
    }

    func runSearch(debounced: Bool, preserveSelection: Bool = false) {
        let generation = cancelToken.advance()
        searchTask?.cancel()
        countTask?.cancel()
        moreTask?.cancel()
        isLoadingMore = false
        guard let appState else { return }

        let accounts = unlockedAccounts()
        let inputs = accounts.map { account in
            GlobalSearchAccountInput(
                account: account,
                freshness: MailboxFreshness.memorySnapshot(account, state: appState)
            )
        }
        let snapshotCriteria = criteria
        let cancelBox = cancelToken
        isSearching = true

        searchTask = Task { [weak self] in
            if debounced {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled, cancelBox.isCurrent(generation) else { return }

            // Stage 1: Fast paginated fetch on the isolated `.background` SQLite read lane (never blocks MainActor UI reads).
            let result: GlobalSearchResultPage = await Self.runBackgroundRead {
                GlobalSearchEngine.search(
                    accounts: inputs,
                    criteria: snapshotCriteria,
                    cursor: nil,
                    limit: GlobalSearchEngine.defaultPageSize,
                    includeCounts: false,
                    store: .shared,
                    shouldCancel: { !cancelBox.isCurrent(generation) }
                )
            }
            guard let self, !Task.isCancelled, cancelBox.isCurrent(generation) else { return }
            self.hits = result.hits
            self.totalMatching = result.totalMatching
            self.totalIsExact = result.totalIsExact
            if result.totalIsExact && snapshotCriteria.selectedAccountID == nil {
                self.accountHitCounts = result.accountHitCounts
            }
            self.hasMore = result.hasMore
            self.nextCursor = result.nextCursor
            self.freshnessDetails = result.freshnessDetails
            self.isSearching = false

            if preserveSelection, let current = self.selectedHitID, self.hits.contains(where: { $0.id == current }) {
                // Keep open message intact.
            } else if let current = self.selectedHitID, !self.hits.contains(where: { $0.id == current }) {
                self.selectHit(nil)
            }

            // Stage 2: Exact per-account counts & total in the background (skipped if Stage 1 already knows exact counts for all accounts).
            let needsCounts = !result.totalIsExact || snapshotCriteria.selectedAccountID != nil
            guard needsCounts else { return }
            self.countTask = Task { [weak self] in
                let computed = await Self.runBackgroundRead {
                    GlobalSearchEngine.computeCounts(
                        accounts: inputs,
                        criteria: snapshotCriteria,
                        store: .shared,
                        shouldCancel: { !cancelBox.isCurrent(generation) }
                    )
                }
                guard let self, let computed, !Task.isCancelled, cancelBox.isCurrent(generation) else { return }
                self.accountHitCounts = computed.accountHitCounts
                self.totalMatching = computed.totalMatching
                self.totalIsExact = true
            }
        }
    }

    func loadMore() {
        guard hasMore, !isLoadingMore, !isSearching, let cursor = nextCursor, let appState else { return }
        let generation = cancelToken.current
        let accounts = unlockedAccounts()
        let inputs = accounts.map { account in
            GlobalSearchAccountInput(
                account: account,
                freshness: MailboxFreshness.memorySnapshot(account, state: appState)
            )
        }
        let snapshotCriteria = criteria
        let cancelBox = cancelToken
        isLoadingMore = true

        moreTask = Task { [weak self] in
            let result: GlobalSearchResultPage = await Self.runBackgroundRead {
                GlobalSearchEngine.search(
                    accounts: inputs,
                    criteria: snapshotCriteria,
                    cursor: cursor,
                    limit: GlobalSearchEngine.defaultPageSize,
                    includeCounts: false,
                    store: .shared,
                    shouldCancel: { !cancelBox.isCurrent(generation) }
                )
            }
            guard let self, !Task.isCancelled, cancelBox.isCurrent(generation) else { return }
            let existing = Set(self.hits.map(\.id))
            let fresh = result.hits.filter { !existing.contains($0.id) }
            self.hits.append(contentsOf: fresh)
            self.hasMore = result.hasMore && !fresh.isEmpty
            self.nextCursor = result.nextCursor
            self.isLoadingMore = false
        }
    }

    /// Runs a synchronous SQLite query on a dedicated background queue using `.background` read lane so UI reads never stall.
    private nonisolated static func runBackgroundRead<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            searchQueue.async {
                let value = MailboxCacheStore.$currentReadLane.withValue(.background) {
                    work()
                }
                continuation.resume(returning: value)
            }
        }
    }

    // MARK: - Selection & Reading Host

    func selectHit(_ id: String?) {
        selectedHitID = id
        guard let id, let hit = hits.first(where: { $0.id == id }), let appState else {
            for host in readerHosts.values { host.select(nil) }
            return
        }
        let host = readerHost(for: hit.accountID)
        for (accountID, other) in readerHosts where accountID != hit.accountID {
            other.select(nil)
        }
        host.openSearchSummary(hit.summary, appState: appState)
    }

    private func readerHost(for accountID: UUID) -> MailboxReaderModel {
        if let existing = readerHosts[accountID] { return existing }
        let host = MailboxReaderModel(accountID: accountID, folder: "", tag: nil, isSearchHost: true)
        host.onMutation = { [weak self] mutation in
            self?.handleReaderMutation(mutation)
        }
        readerObservers[accountID] = Publishers.Merge(
            host.$actionError.map { _ in () },
            host.$newTagRequest.map { _ in () }
        )
        .dropFirst(2)
        .sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        readerHosts[accountID] = host
        return host
    }

    private func handleReaderMutation(_ mutation: ReaderMutation) {
        switch mutation {
        case .readChanged(let accountID, let id, let isUnread):
            if let idx = hits.firstIndex(where: { $0.accountID == accountID && $0.summary.id == id }) {
                hits[idx].summary.isUnread = isUnread
            }
        case .starChanged(let accountID, let id, let isStarred):
            applyStarredToHit(accountID: accountID, id: id, isStarred: isStarred)
        case .removed(let accountID, let id):
            let removedID = "\(accountID.uuidString)|\(id)"
            if let idx = hits.firstIndex(where: { $0.id == removedID }) {
                hits.remove(at: idx)
                totalMatching = max(totalMatching - 1, 0)
                if let prev = accountHitCounts[accountID] {
                    accountHitCounts[accountID] = max(prev - 1, 0)
                }
                if selectedHitID == removedID {
                    let next = hits.indices.contains(idx) ? hits[idx].id : hits.last?.id
                    selectHit(next)
                }
            }
        case .tagsChanged:
            refreshTags()
            let currentSummaries = hits.map(\.summary)
            Task { [weak self] in
                let updated = await Self.runBackgroundRead {
                    MailboxCacheStore.shared.attachTags(currentSummaries)
                }
                guard let self else { return }
                let tagsByKey = Dictionary(
                    uniqueKeysWithValues: updated.map { ("\($0.accountID.uuidString)|\($0.id)", $0.tags) }
                )
                for i in self.hits.indices {
                    if let freshTags = tagsByKey[self.hits[i].id], self.hits[i].summary.tags != freshTags {
                        self.hits[i].summary.tags = freshTags
                    }
                }
            }
        }
    }

    private func applyStarredToHit(accountID: UUID, id: String, isStarred: Bool) {
        guard let idx = hits.firstIndex(where: { $0.accountID == accountID && $0.summary.id == id }) else { return }
        var labels = hits[idx].summary.labels
        if isStarred {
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
        hits[idx].summary.labels = labels
    }

    // MARK: - Row Quick Actions (Work without forcing selection change)

    func toggleStar(hit: GlobalSearchHitItem) {
        if hit.id == selectedHitID {
            activeReader.toggleStar(id: hit.summary.id)
            return
        }
        guard let appState, let account = appState.account(id: hit.accountID) else { return }
        let targetStarred = !hit.summary.isStarred
        applyStarredToHit(accountID: hit.accountID, id: hit.summary.id, isStarred: targetStarred)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await appState.provider(for: account).modify(
                    id: hit.summary.id,
                    action: targetStarred ? .star : .unstar,
                    label: nil
                )
            } catch {
                self.applyStarredToHit(accountID: hit.accountID, id: hit.summary.id, isStarred: !targetStarred)
                self.readerHost(for: hit.accountID).actionError = error.localizedDescription
            }
        }
    }

    func toggleRead(hit: GlobalSearchHitItem) {
        if hit.id == selectedHitID {
            activeReader.toggleRead(id: hit.summary.id)
            return
        }
        guard let appState, let account = appState.account(id: hit.accountID) else { return }
        let targetUnread = !hit.summary.isUnread
        if let idx = hits.firstIndex(where: { $0.id == hit.id }) {
            hits[idx].summary.isUnread = targetUnread
        }
        let targetFolder = hit.summary.mailbox ?? "INBOX"
        Task { [weak self] in
            guard let self else { return }
            do {
                try await appState.provider(for: account).modify(
                    id: hit.summary.id,
                    action: targetUnread ? .markUnread : .markRead,
                    label: nil
                )
                appState.adjustUnseen(accountID: hit.accountID, folder: targetFolder, delta: targetUnread ? 1 : -1)
            } catch {
                if let idx = self.hits.firstIndex(where: { $0.id == hit.id }) {
                    self.hits[idx].summary.isUnread = !targetUnread
                }
                self.readerHost(for: hit.accountID).actionError = error.localizedDescription
            }
        }
    }

    func remove(hit: GlobalSearchHitItem, _ removal: MailboxReaderModel.Removal) {
        if hit.id == selectedHitID {
            activeReader.remove(id: hit.summary.id, removal)
            return
        }
        guard let appState else { return }
        let host = readerHost(for: hit.accountID)
        host.openSearchSummary(hit.summary, appState: appState)
        host.remove(id: hit.summary.id, removal)
    }

    func copyLink(hit: GlobalSearchHitItem) {
        let url = MessageLink(accountID: hit.accountID, messageID: hit.summary.id).url.absoluteString
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        showToast("Copied link")
    }

    /// Jumps from Search to the message's real account and folder in the main split view.
    func revealInFolder(hit: GlobalSearchHitItem) {
        guard let appState, let account = appState.account(id: hit.accountID) else { return }
        let folder = resolvedFolderName(for: hit.summary, account: account, appState: appState)
        if hit.id == selectedHitID, let loaded = activeReader.openMessage, loaded.id == hit.summary.id {
            appState.messageOpenRequest = MessageOpenRequest(
                accountID: account.id,
                folder: folder,
                messageID: hit.summary.id,
                message: loaded,
                error: nil
            )
            return
        }
        Task {
            var message: MailMessage?
            var failure: String?
            do {
                message = try await appState.provider(for: account).getMessage(id: hit.summary.id)
            } catch {
                failure = error.localizedDescription
            }
            appState.messageOpenRequest = MessageOpenRequest(
                accountID: account.id,
                folder: folder,
                messageID: hit.summary.id,
                message: message,
                error: failure
            )
        }
    }

    private func resolvedFolderName(for summary: MailSummary, account: MailAccount, appState: AppState) -> String {
        let folders = appState.mailFolders(for: account).filter(\.selectable)
        let inbox = folders.first { MailboxMatcher.kind(ofName: $0.name) == .inbox }?.name ?? "INBOX"
        guard let candidate = summary.mailbox ?? MessageLocator.parse(summary.id).imapFolder, !candidate.isEmpty else {
            return inbox
        }
        guard !folders.isEmpty else { return candidate }
        if let match = folders.first(where: {
            $0.name.caseInsensitiveCompare(candidate) == .orderedSame || $0.remoteID == candidate
        }) {
            return match.name
        }
        let kind = MailboxMatcher.kind(ofName: candidate)
        if kind != .other, let match = folders.first(where: { MailboxMatcher.kind(ofName: $0.name) == kind }) {
            return match.name
        }
        return candidate
    }

    // MARK: - Per-Account Folder Filter Helpers

    func visibleFolders(for account: MailAccount) -> [ReaderFolder] {
        guard let appState else { return [] }
        return ReaderFolders.visible(appState.mailFolders(for: account))
    }

    func selectedFolders(for account: MailAccount) -> Set<String> {
        if let explicit = criteria.accountFolders[account.id] { return explicit }
        return Set(visibleFolders(for: account).map(\.name))
    }

    func hasCustomFolderFilter(for account: MailAccount) -> Bool {
        guard let subset = criteria.accountFolders[account.id] else { return false }
        let all = Set(visibleFolders(for: account).map(\.name))
        return all.isEmpty ? true : subset != all
    }

    func toggleFolder(_ folderName: String, in account: MailAccount) {
        let all = Set(visibleFolders(for: account).map(\.name))
        var current = selectedFolders(for: account)
        if current.contains(folderName) {
            current.remove(folderName)
        } else {
            current.insert(folderName)
        }
        if !all.isEmpty && current == all {
            criteria.accountFolders.removeValue(forKey: account.id)
        } else {
            criteria.accountFolders[account.id] = current
        }
        filtersChanged()
    }

    func selectAllFolders(in account: MailAccount) {
        criteria.accountFolders.removeValue(forKey: account.id)
        filtersChanged()
    }

    func selectNoFolders(in account: MailAccount) {
        criteria.accountFolders[account.id] = []
        filtersChanged()
    }

    // MARK: - Saved & Recent Searches

    func recordCurrentSearch(pinImmediately: Bool) {
        guard !criteria.isEmpty else { return }
        savedEntries = SavedSearchStore.record(
            criteria: criteria,
            in: savedEntries,
            pinImmediately: pinImmediately
        )
        savedStore.save(savedEntries)
        if pinImmediately {
            showToast("Pinned to Saved Searches")
        }
    }

    func apply(_ entry: SavedSearchEntry) {
        criteria = entry.criteria
        savedEntries = SavedSearchStore.record(
            criteria: entry.criteria,
            in: savedEntries,
            pinImmediately: entry.isPinned
        )
        savedStore.save(savedEntries)
        runSearch(debounced: false)
    }

    func togglePin(_ id: UUID) {
        savedEntries = SavedSearchStore.togglePin(id: id, in: savedEntries)
        savedStore.save(savedEntries)
        if let entry = savedEntries.first(where: { $0.id == id }) {
            showToast(entry.isPinned ? "Pinned to Saved" : "Unpinned")
        }
    }

    func rename(_ id: UUID, newName: String) {
        savedEntries = SavedSearchStore.rename(id: id, newName: newName, in: savedEntries)
        savedStore.save(savedEntries)
    }

    func deleteEntry(_ id: UUID) {
        savedEntries = SavedSearchStore.delete(id: id, in: savedEntries)
        savedStore.save(savedEntries)
    }

    func clearRecents() {
        savedEntries = SavedSearchStore.clearRecents(in: savedEntries)
        savedStore.save(savedEntries)
    }

    func accountNamesMap() -> [UUID: String] {
        Dictionary(uniqueKeysWithValues: unlockedAccounts().map { account in
            (account.id, TaggedMailModel.label(for: account))
        })
    }

    func folderCountsMap() -> [UUID: Int] {
        Dictionary(uniqueKeysWithValues: unlockedAccounts().map { account in
            (account.id, visibleFolders(for: account).count)
        })
    }

    func showToast(_ text: String) {
        toastMessage = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, self?.toastMessage == text else { return }
            self?.toastMessage = nil
        }
    }
}

// MARK: - Middle Column (Tabs: Filters | Saved)

struct GlobalSearchMiddleColumn: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: GlobalSearchModel
    @State private var renameDraft = ""

    var body: some View {
        let accounts = appState.unlockedVaults.flatMap(\.accounts)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Search Sidebar", selection: $model.middleTab) {
                    Text("Accounts").tag(GlobalSearchTab.filters)
                    Text(model.pinnedSearches.isEmpty ? "Saved" : "Saved (\(model.pinnedSearches.count))")
                        .tag(GlobalSearchTab.saved)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)

            List {
                switch model.middleTab {
                case .filters:
                    accountsSection(accounts)
                    if !model.allTags.isEmpty {
                        tagsSection
                    }
                case .saved:
                    savedSection
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        .background(Color(nsColor: .controlBackgroundColor).ignoresSafeArea(edges: .top))
        .onAppear {
            model.start(appState: appState)
            for account in accounts where appState.mailFolders(for: account).isEmpty {
                appState.refreshFolders(for: account)
            }
        }
        .alert(
            "Rename Saved Search",
            isPresented: Binding(
                get: { model.renamingEntry != nil },
                set: { if !$0 { model.renamingEntry = nil } }
            )
        ) {
            TextField("Name (leave blank to use query)", text: $renameDraft)
            Button("Save") {
                if let entry = model.renamingEntry {
                    model.rename(entry.id, newName: renameDraft)
                }
                model.renamingEntry = nil
            }
            Button("Cancel", role: .cancel) { model.renamingEntry = nil }
        }
        .onChange(of: model.renamingEntry) { _, entry in
            renameDraft = entry?.customName ?? ""
        }
    }

    private func accountsSection(_ accounts: [MailAccount]) -> some View {
        Section {
            allAccountsRow
            ForEach(accounts) { account in
                GlobalSearchAccountRow(model: model, account: account)
            }
        } header: {
            HStack {
                Text("Accounts")
                Spacer()
                if model.criteria.selectedAccountID != nil || !model.criteria.accountFolders.isEmpty {
                    Button("Reset") {
                        model.criteria.selectedAccountID = nil
                        model.criteria.accountFolders = [:]
                        model.filtersChanged()
                    }
                    .font(.caption2)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var allAccountsRow: some View {
        let isSelected = model.criteria.selectedAccountID == nil
        return Button {
            model.criteria.selectedAccountID = nil
            model.filtersChanged()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "tray.2")
                    .frame(width: 24)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                Text("All Accounts")
                    .fontWeight(isSelected ? .semibold : .regular)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(model.allAccountsTotalHits)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isSelected ? .white : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(isSelected ? Color.accentColor : Color.secondary.opacity(0.16)))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var tagsSection: some View {
        Section("Tags") {
            ForEach(model.allTags) { tag in
                let isSelected = model.criteria.selectedTag.map { TagName.key($0) == tag.id } ?? false
                Button {
                    model.criteria.selectedTag = isSelected ? nil : tag.name
                    model.filtersChanged()
                } label: {
                    HStack {
                        Image(systemName: "tag.fill")
                            .foregroundStyle(tag.color?.color ?? .secondary)
                        Text(tag.name)
                            .lineLimit(1)
                        Spacer()
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var savedSection: some View {
        if model.pinnedSearches.isEmpty && model.recentSearches.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "pin")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text("No saved or recent searches yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text("Press Return in the search bar to save a recent search, or click Pin to keep it here with all its filters.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .listRowBackground(Color.clear)
        } else {
            if !model.pinnedSearches.isEmpty {
                Section("Pinned") {
                    ForEach(model.pinnedSearches) { entry in
                        GlobalSavedSearchRow(model: model, entry: entry)
                    }
                }
            }
            if !model.recentSearches.isEmpty {
                Section {
                    ForEach(model.recentSearches) { entry in
                        GlobalSavedSearchRow(model: model, entry: entry)
                    }
                } header: {
                    HStack {
                        Text("Recent")
                        Spacer()
                        Button("Clear") { model.clearRecents() }
                            .font(.caption2)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct GlobalSearchAccountRow: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: GlobalSearchModel
    let account: MailAccount
    @State private var showFolderPicker = false

    private var label: String { TaggedMailModel.label(for: account) }
    private var isSelected: Bool { model.criteria.selectedAccountID == account.id }
    private var isCustomFolders: Bool { model.hasCustomFolderFilter(for: account) }
    private var visibleFolders: [ReaderFolder] { model.visibleFolders(for: account) }
    private var selectedFolders: Set<String> { model.selectedFolders(for: account) }
    private var hitCount: Int { model.accountHitCounts[account.id] ?? 0 }

    var body: some View {
        HStack(spacing: 8) {
            // Avatar with downward chevron opens this account's folder multi-select popover.
            Button {
                if appState.mailFolders(for: account).isEmpty {
                    appState.refreshFolders(for: account)
                }
                showFolderPicker.toggle()
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    Circle()
                        .fill(isCustomFolders ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.16))
                        .frame(width: 24, height: 24)
                        .overlay {
                            Text(String(label.prefix(1)).uppercased())
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(isCustomFolders || isSelected ? Color.accentColor : .primary)
                        }
                    Circle()
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .frame(width: 11, height: 11)
                        .overlay {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 6.5, weight: .bold))
                                .foregroundStyle(isCustomFolders ? Color.accentColor : .secondary)
                        }
                        .offset(x: 2, y: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Choose folders for \(label)")
            .popover(isPresented: $showFolderPicker, arrowEdge: .trailing) {
                GlobalAccountFolderPopover(model: model, account: account)
                    .environmentObject(appState)
            }

            Button {
                model.criteria.selectedAccountID = isSelected ? nil : account.id
                model.filtersChanged()
            } label: {
                HStack(spacing: 4) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(label)
                            .fontWeight(isSelected ? .semibold : .regular)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if isCustomFolders {
                            Text("\(selectedFolders.count)/\(max(visibleFolders.count, selectedFolders.count)) folders")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    Text("\(hitCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(isSelected ? .white : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(isSelected ? Color.accentColor : Color.secondary.opacity(0.16)))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(account.email)
        }
        .padding(.vertical, 1)
    }
}

private struct GlobalAccountFolderPopover: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: GlobalSearchModel
    let account: MailAccount

    var body: some View {
        let folders = model.visibleFolders(for: account)
        let chosen = model.selectedFolders(for: account)
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(TaggedMailModel.label(for: account))
                    .font(.headline)
                    .lineLimit(1)
                Text(account.email)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                Button("Select All") { model.selectAllFolders(in: account) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!model.hasCustomFolderFilter(for: account))
                Button("Select None") { model.selectNoFolders(in: account) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(chosen.isEmpty)
            }

            Divider()

            if folders.isEmpty {
                Text("No cached folders yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(folders) { folder in
                            Toggle(isOn: Binding(
                                get: { chosen.contains(folder.name) },
                                set: { _ in model.toggleFolder(folder.name, in: account) }
                            )) {
                                HStack(spacing: 6) {
                                    Image(systemName: folder.systemImage)
                                        .foregroundStyle(folder.kind == .spam || folder.kind == .trash ? .orange : .secondary)
                                        .frame(width: 14)
                                    Text(folder.title)
                                        .font(.callout)
                                        .lineLimit(1)
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(12)
        .frame(width: 240)
    }
}

private struct GlobalSavedSearchRow: View {
    @ObservedObject var model: GlobalSearchModel
    let entry: SavedSearchEntry
    @State private var isHovered = false

    var body: some View {
        let names = model.accountNamesMap()
        let counts = model.folderCountsMap()
        let title = entry.displayTitle(accountNames: names, folderCounts: counts)
        let sub = entry.subtitle(accountNames: names, folderCounts: counts)
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: entry.isPinned ? "pin.fill" : "clock.arrow.circlepath")
                .font(.caption)
                .foregroundStyle(entry.isPinned ? Color.accentColor : .secondary)
                .padding(.top, 2)

            Button {
                model.apply(entry)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(entry.isPinned ? .medium : .regular))
                        .lineLimit(1)
                    if let sub {
                        Text(sub)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovered {
                Button {
                    model.togglePin(entry.id)
                } label: {
                    Image(systemName: entry.isPinned ? "pin.slash" : "pin")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(entry.isPinned ? "Unpin search" : "Pin to save search")
            }
        }
        .padding(.vertical, 2)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button(entry.isPinned ? "Unpin" : "Pin Search") { model.togglePin(entry.id) }
            Button("Rename…") { model.renamingEntry = entry }
            Divider()
            Button("Delete", role: .destructive) { model.deleteEntry(entry.id) }
        }
    }
}

// MARK: - 3-Panel Search Columns (Panel 2 List + Panel 3 Reader)

struct GlobalSearchListColumn: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: GlobalSearchModel
    @State private var focusToken: Int = 0
    @State private var showAccountsPopover = false
    @State private var showSavedPopover = false
    @State private var showSyntaxPopover = false
    @State private var showCustomDatePopover = false
    @State private var showFreshnessPopover = false
    @State private var renameDraft = ""

    private static let syntaxHints: [(label: String, insert: String, help: String)] = [
        ("from:", "from:", "Match sender name or email (from:me for yourself)"),
        ("to:", "to:", "Match recipient in To, Cc, or Bcc"),
        ("subject:", "subject:", "Match words in the subject line"),
        ("filename:pdf", "filename:pdf", "Match messages with an attachment filename"),
        ("larger:5M", "larger:5M", "Match stored messages larger than a size"),
        ("\"phrase\"", "\"\"", "Match an exact phrase in order"),
        ("OR", "OR ", "Match either term"),
        ("-exclude", "-", "Exclude matching messages")
    ]

    var body: some View {
        let accounts = appState.unlockedVaults.flatMap(\.accounts)
        let showsAccount = model.criteria.selectedAccountID == nil && accounts.count > 1
        let hasFreshnessWarning = model.freshnessDetails.contains { !$0.complete || !$0.bodiesSearchable || $0.syncState != "idle" }

        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                UnifiedPanelSearchBar(
                    text: $model.criteria.query,
                    placeholder: "Search across all mail…",
                    focusToken: focusToken,
                    onSubmit: {
                        model.recordCurrentSearch(pinImmediately: false)
                        model.runSearch(debounced: false)
                    },
                    onClear: {
                        model.queryChanged()
                        focusToken += 1
                    }
                ) {
                    if !model.criteria.isEmpty {
                        Button {
                            model.recordCurrentSearch(pinImmediately: true)
                        } label: {
                            Image(systemName: "pin")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Pin current query and filters to Saved Searches")
                    }

                    Button {
                        showSyntaxPopover.toggle()
                    } label: {
                        Image(systemName: "questionmark.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Search syntax operators")
                    .popover(isPresented: $showSyntaxPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Search Operators").font(.headline)
                            ForEach(Self.syntaxHints, id: \.label) { hint in
                                Button {
                                    model.appendSyntaxToken(hint.insert)
                                    showSyntaxPopover = false
                                    focusToken += 1
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(hint.label)
                                            .font(.caption.monospaced().weight(.medium))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Color.secondary.opacity(0.14), in: Capsule())
                                        Text(hint.help)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(12)
                        .frame(width: 340)
                    }
                }
                .onChange(of: model.criteria.query) { _, _ in model.queryChanged() }

                // Row 1: Dropdowns (no pill)
                FlowLayout(spacing: 10) {
                    accountsDropdown(accounts: accounts)
                    savedDropdown
                    if !model.allTags.isEmpty {
                        tagsDropdown
                    }
                    dateDropdown
                    junkDropdown
                }

                // Row 2: Uniform capsule pills
                FlowLayout(spacing: 6) {
                    PanelFilterToggleChip(title: "Unread", icon: "circle.inset.filled", isOn: boolBinding(\.unreadOnly))
                    PanelFilterToggleChip(title: "Attachment", icon: "paperclip", isOn: boolBinding(\.hasAttachmentOnly))
                    PanelFilterToggleChip(title: "Starred", icon: "star.fill", isOn: boolBinding(\.starredOnly))
                    PanelFilterToggleChip(title: "Sent", icon: "paperplane", isOn: sentBinding)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))

            Divider()

            HStack(spacing: 6) {
                let countText = model.totalIsExact
                    ? "\(model.totalMatching.formatted()) result\(model.totalMatching == 1 ? "" : "s")"
                    : "\(model.totalMatching.formatted())+ results"
                Text(countText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !model.freshnessDetails.isEmpty {
                    Button {
                        showFreshnessPopover.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundStyle(hasFreshnessWarning ? .orange : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Local search coverage & sync status")
                    .popover(isPresented: $showFreshnessPopover, arrowEdge: .bottom) {
                        FreshnessInfoPopover(details: model.freshnessDetails)
                    }
                }
                Spacer()
                if model.isSearching {
                    ProgressView().controlSize(.mini)
                }
                if model.criteria.hasActiveFilters {
                    Button("Reset") { model.resetFilters() }
                        .font(.caption2)
                        .buttonStyle(.link)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            if model.hits.isEmpty && !model.isSearching {
                ContentUnavailableView {
                    Label("No Matching Messages", systemImage: "magnifyingglass")
                } description: {
                    Text(model.criteria.isEmpty ? "No locally stored messages found yet." : "Try broadening your search terms or resetting filters.")
                } actions: {
                    if !model.criteria.isEmpty {
                        Button("Clear Search & Filters") { model.clearAll() }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $model.selectedHitID) {
                    ForEach(model.hits) { hit in
                        let accountName = appState.account(id: hit.accountID).map(TaggedMailModel.label(for:)) ?? hit.summary.accountEmail
                        SearchHitRow(
                            hit: hit,
                            accountLabel: showsAccount ? accountName : nil,
                            tagColor: model.tagColor,
                            onToggleStar: { model.toggleStar(hit: hit) }
                        )
                        .tag(hit.id as String?)
                        .contextMenu {
                            Button(hit.summary.isUnread ? "Mark as Read" : "Mark as Unread") {
                                model.toggleRead(hit: hit)
                            }
                            Button(hit.summary.isStarred ? "Remove Star" : "Star") {
                                model.toggleStar(hit: hit)
                            }
                            Button("Copy Link") { model.copyLink(hit: hit) }
                            Button("Open in Folder") { model.revealInFolder(hit: hit) }
                            Divider()
                            Button("Archive") { model.remove(hit: hit, .archive) }
                            Button("Move to Trash") { model.remove(hit: hit, .trash) }
                        }
                    }
                    if model.hasMore {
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
                    if let hit = model.selectedHit, model.activeReader.canTrash {
                        model.remove(hit: hit, .trash)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            model.start(appState: appState)
            focusToken += 1
        }
        .onChange(of: appState.searchFocusRequest) { _, _ in
            focusToken += 1
        }
        .onChange(of: appState.cacheRevision) { _, _ in
            model.cacheDidChange()
        }
        .onChange(of: model.selectedHitID) { _, newValue in
            model.selectHit(newValue)
        }
        .alert(
            "Rename Saved Search",
            isPresented: Binding(
                get: { model.renamingEntry != nil },
                set: { if !$0 { model.renamingEntry = nil } }
            )
        ) {
            TextField("Name (leave blank to use query)", text: $renameDraft)
            Button("Save") {
                if let entry = model.renamingEntry {
                    model.rename(entry.id, newName: renameDraft)
                }
                model.renamingEntry = nil
            }
            Button("Cancel", role: .cancel) { model.renamingEntry = nil }
        }
        .onChange(of: model.renamingEntry) { _, entry in
            renameDraft = entry?.customName ?? ""
        }
    }

    private func accountsDropdown(accounts: [MailAccount]) -> some View {
        let active = model.criteria.selectedAccountID != nil || !model.criteria.accountFolders.isEmpty
        let title: String = {
            if let id = model.criteria.selectedAccountID, let acc = appState.account(id: id) {
                return TaggedMailModel.label(for: acc)
            }
            return "Accounts"
        }()
        return Button {
            showAccountsPopover.toggle()
        } label: {
            HStack(spacing: 3) {
                PanelDropdownLabel(title: title, icon: "tray.2", active: active)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showAccountsPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Accounts & Folders").font(.headline)
                    Spacer()
                    if active {
                        Button("Reset") {
                            model.criteria.selectedAccountID = nil
                            model.criteria.accountFolders = [:]
                            model.filtersChanged()
                        }
                        .font(.caption)
                        .buttonStyle(.link)
                    }
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Button {
                            model.criteria.selectedAccountID = nil
                            model.filtersChanged()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "tray.2")
                                    .frame(width: 24)
                                    .foregroundStyle(model.criteria.selectedAccountID == nil ? Color.accentColor : .secondary)
                                Text("All Accounts")
                                    .fontWeight(model.criteria.selectedAccountID == nil ? .semibold : .regular)
                                Spacer()
                                Text("\(model.allAccountsTotalHits)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        ForEach(accounts) { account in
                            GlobalSearchAccountRow(model: model, account: account)
                                .environmentObject(appState)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
            .padding(12)
            .frame(width: 260)
        }
    }

    private var savedDropdown: some View {
        Button {
            showSavedPopover.toggle()
        } label: {
            HStack(spacing: 3) {
                PanelDropdownLabel(title: "Saved", icon: "pin", active: false)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showSavedPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Saved & Recent").font(.headline)
                    Spacer()
                    if !model.recentSearches.isEmpty {
                        Button("Clear Recents") { model.clearRecents() }
                            .font(.caption)
                            .buttonStyle(.link)
                    }
                }
                Divider()
                if model.pinnedSearches.isEmpty && model.recentSearches.isEmpty {
                    Text("Press Return in the search bar to save a recent search, or click Pin to keep it here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            if !model.pinnedSearches.isEmpty {
                                Text("Pinned").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                                ForEach(model.pinnedSearches) { entry in
                                    GlobalSavedSearchRow(model: model, entry: entry)
                                }
                            }
                            if !model.recentSearches.isEmpty {
                                Text("Recent").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                                    .padding(.top, model.pinnedSearches.isEmpty ? 0 : 4)
                                ForEach(model.recentSearches) { entry in
                                    GlobalSavedSearchRow(model: model, entry: entry)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 280)
                }
            }
            .padding(12)
            .frame(width: 280)
        }
    }

    private var tagsDropdown: some View {
        let active = model.criteria.selectedTag != nil
        return Menu {
            Button {
                model.criteria.selectedTag = nil
                model.filtersChanged()
            } label: {
                HStack {
                    Text("All Tags")
                    if !active { Image(systemName: "checkmark") }
                }
            }
            Divider()
            ForEach(model.allTags) { tag in
                let isSelected = model.criteria.selectedTag.map { TagName.key($0) == tag.id } ?? false
                Button {
                    model.criteria.selectedTag = isSelected ? nil : tag.name
                    model.filtersChanged()
                } label: {
                    HStack {
                        Text(tag.name)
                        if isSelected { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            PanelDropdownLabel(title: model.criteria.selectedTag ?? "Tag", icon: "tag", active: active)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var dateDropdown: some View {
        let active = model.criteria.dateMode != .any
        return Menu {
            ForEach(GlobalSearchDateMode.allCases) { mode in
                Button {
                    model.criteria.dateMode = mode
                    if mode == .custom { showCustomDatePopover = true }
                    model.filtersChanged()
                } label: {
                    HStack {
                        Text(mode.rawValue)
                        if model.criteria.dateMode == mode { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            PanelDropdownLabel(title: dateTitle, icon: "calendar", active: active)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .popover(isPresented: $showCustomDatePopover, arrowEdge: .bottom) {
            CustomDateRangePopover(model: model)
        }
    }

    private var junkDropdown: some View {
        let scope = model.criteria.junkScope
        let active = scope != .exclude
        return Menu {
            ForEach(GlobalSearchJunkScope.allCases) { option in
                Button {
                    model.criteria.junkScope = option
                    if option == .only { model.criteria.sentOnly = false }
                    model.filtersChanged()
                } label: {
                    HStack {
                        Label(option.rawValue, systemImage: option.systemImage)
                        if scope == option { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            PanelDropdownLabel(
                title: scope.pillTitle,
                icon: scope.systemImage,
                active: active,
                activeTint: scope == .only ? .orange : .accentColor
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var dateTitle: String {
        switch model.criteria.dateMode {
        case .any: return "Any time"
        case .week: return "Past 7 days"
        case .month: return "Past 30 days"
        case .year: return "Past year"
        case .custom:
            let fmt = Date.FormatStyle().month(.abbreviated).day()
            if model.criteria.useCustomFrom && model.criteria.useCustomTo {
                return "\(model.criteria.customFrom.formatted(fmt))–\(model.criteria.customTo.formatted(fmt))"
            } else if model.criteria.useCustomFrom {
                return "From \(model.criteria.customFrom.formatted(fmt))"
            } else if model.criteria.useCustomTo {
                return "Until \(model.criteria.customTo.formatted(fmt))"
            }
            return "Custom"
        }
    }

    private func boolBinding(_ keyPath: WritableKeyPath<GlobalSearchCriteria, Bool>) -> Binding<Bool> {
        Binding(
            get: { model.criteria[keyPath: keyPath] },
            set: { newValue in
                model.criteria[keyPath: keyPath] = newValue
                model.filtersChanged()
            }
        )
    }

    private var sentBinding: Binding<Bool> {
        Binding(
            get: { model.criteria.sentOnly },
            set: { newValue in
                model.criteria.sentOnly = newValue
                if newValue && model.criteria.junkScope == .only {
                    model.criteria.junkScope = .exclude
                }
                model.filtersChanged()
            }
        )
    }
}

struct GlobalSearchReadingColumn: View {
    @ObservedObject var model: GlobalSearchModel

    var body: some View {
        MessageReadingPane(model: model.activeReader)
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .toolbar { ReaderToolbar(model: model.activeReader) }
            .modifier(ReaderAlerts(model: model.alertingReader))
            .overlay(alignment: .bottom) {
                if let toast = model.toastMessage {
                    Text(toast)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(radius: 4)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.16), value: model.toastMessage)
    }
}

// MARK: - Detail Column (Full-Width Search Bar + Syntax Row + Quick Filter Bar + Results & Reader)

struct GlobalSearchDetailView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: GlobalSearchModel
    @AppStorage("reader.listColumnWidth") private var listWidth: Double = 340
    @FocusState private var searchFocused: Bool
    @State private var showFreshnessPopover = false
    @State private var showSyntaxPopover = false

    private static let listRange: ClosedRange<Double> = 240...600
    private static let readerMinWidth: Double = 300

    /// Operators NOT covered by the Quick Filter bar buttons.
    private static let syntaxHints: [(label: String, insert: String, help: String)] = [
        ("from:", "from:", "Match sender name or email (from:me for yourself)"),
        ("to:", "to:", "Match recipient in To, Cc, or Bcc"),
        ("subject:", "subject:", "Match words in the subject line"),
        ("filename:pdf", "filename:pdf", "Match messages with an attachment filename"),
        ("larger:5M", "larger:5M", "Match stored messages larger than a size"),
        ("\"phrase\"", "\"\"", "Match an exact phrase in order"),
        ("OR", "OR ", "Match either term"),
        ("-exclude", "-", "Exclude matching messages")
    ]

    var body: some View {
        VStack(spacing: 0) {
            GlobalQuickFilterBar(model: model)
            Divider()

            GeometryReader { geometry in
                let available = Double(geometry.size.width) - Double(ColumnResizeHandle.hitWidth)
                let width = max(Self.listRange.lowerBound, min(listWidth, available - Self.readerMinWidth))
                HStack(spacing: 0) {
                    resultsListPane
                        .frame(width: width)
                        .frame(maxHeight: .infinity, alignment: .top)
                    ColumnResizeHandle(width: $listWidth, range: Self.listRange)
                    readingPane
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toastMessage {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 4)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.16), value: model.toastMessage)
        .onAppear {
            model.start(appState: appState)
            focusSearchField()
        }
        .onChange(of: appState.searchFocusRequest) { _, _ in
            focusSearchField()
        }
        .onChange(of: appState.cacheRevision) { _, _ in
            model.cacheDidChange()
        }
        .onChange(of: model.selectedHitID) { _, newValue in
            model.selectHit(newValue)
        }
        .modifier(ReaderAlerts(model: model.alertingReader))
    }

    private func focusSearchField() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            searchFocused = true
        }
    }

    private var searchInputField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.body)
                .foregroundStyle(.secondary)
            TextField("Search across all mail… (Return saves to Recent)", text: $model.criteria.query)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($searchFocused)
                .onChange(of: model.criteria.query) { _, _ in model.queryChanged() }
                .onSubmit {
                    model.recordCurrentSearch(pinImmediately: false)
                    model.runSearch(debounced: false)
                }

            if !model.criteria.query.isEmpty {
                Button {
                    model.criteria.query = ""
                    model.queryChanged()
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search text")
            }

            if !model.criteria.isEmpty {
                Button {
                    model.recordCurrentSearch(pinImmediately: true)
                } label: {
                    Image(systemName: "pin")
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("Pin current query and filters to Saved Searches")
            }

            Button {
                showSyntaxPopover.toggle()
            } label: {
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Search syntax operators")
            .popover(isPresented: $showSyntaxPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Search Operators")
                        .font(.headline)
                    ForEach(Self.syntaxHints, id: \.label) { hint in
                        Button {
                            model.appendSyntaxToken(hint.insert)
                            showSyntaxPopover = false
                            searchFocused = true
                        } label: {
                            HStack(spacing: 8) {
                                Text(hint.label)
                                    .font(.caption.monospaced().weight(.medium))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                                Text(hint.help)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(12)
                .frame(width: 340)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.primary.opacity(0.14), lineWidth: 1))
    }

    private var resultsListPane: some View {
        let showsAccount = model.criteria.selectedAccountID == nil && appState.unlockedVaults.flatMap(\.accounts).count > 1
        let hasFreshnessWarning = model.freshnessDetails.contains { !$0.complete || !$0.bodiesSearchable || $0.syncState != "idle" }
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                let countText = model.totalIsExact
                    ? "\(model.totalMatching.formatted()) result\(model.totalMatching == 1 ? "" : "s")"
                    : "\(model.totalMatching.formatted())+ results"
                Text(countText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let accID = model.criteria.selectedAccountID, let acc = appState.account(id: accID) {
                    Text("· \(TaggedMailModel.label(for: acc))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !model.freshnessDetails.isEmpty {
                    Button {
                        showFreshnessPopover.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundStyle(hasFreshnessWarning ? .orange : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Local search coverage & sync status")
                    .popover(isPresented: $showFreshnessPopover, arrowEdge: .bottom) {
                        FreshnessInfoPopover(details: model.freshnessDetails)
                    }
                }
                Spacer()
                if model.isSearching {
                    ProgressView().controlSize(.mini)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            if model.hits.isEmpty && !model.isSearching {
                ContentUnavailableView {
                    Label("No Matching Messages", systemImage: "magnifyingglass")
                } description: {
                    Text(model.criteria.isEmpty ? "No locally stored messages found yet." : "Try broadening your search terms or resetting filters.")
                } actions: {
                    if !model.criteria.isEmpty {
                        Button("Clear Search & Filters") { model.clearAll() }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $model.selectedHitID) {
                    ForEach(model.hits) { hit in
                        let accountName = appState.account(id: hit.accountID).map(TaggedMailModel.label(for:)) ?? hit.summary.accountEmail
                        SearchHitRow(
                            hit: hit,
                            accountLabel: showsAccount ? accountName : nil,
                            tagColor: model.tagColor,
                            onToggleStar: { model.toggleStar(hit: hit) }
                        )
                        .tag(hit.id as String?)
                        .contextMenu {
                            Button(hit.summary.isUnread ? "Mark as Read" : "Mark as Unread") {
                                model.toggleRead(hit: hit)
                            }
                            Button(hit.summary.isStarred ? "Remove Star" : "Star") {
                                model.toggleStar(hit: hit)
                            }
                            Button("Copy Link") { model.copyLink(hit: hit) }
                            Button("Open in Folder") { model.revealInFolder(hit: hit) }
                            Divider()
                            Button("Archive") { model.remove(hit: hit, .archive) }
                            Button("Move to Trash") { model.remove(hit: hit, .trash) }
                        }
                    }
                    if model.hasMore {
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
                    if let hit = model.selectedHit, model.activeReader.canTrash {
                        model.remove(hit: hit, .trash)
                    }
                }
            }
        }
    }

    private var readingPane: some View {
        VStack(spacing: 0) {
            if let hit = model.selectedHit {
                let accountName = appState.account(id: hit.accountID).map(TaggedMailModel.label(for:)) ?? hit.summary.accountEmail
                let folderTitle = hit.summary.mailbox.map(ReaderFolders.title(for:)) ?? "Inbox"
                HStack(spacing: 6) {
                    Button {
                        model.revealInFolder(hit: hit)
                    } label: {
                        HStack(spacing: 5) {
                            Text(accountName)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9))
                            Text(folderTitle)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Open this message in \(accountName) › \(folderTitle)")
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color(nsColor: .windowBackgroundColor))
                Divider()
            }
            MessageReadingPane(model: model.activeReader)
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Horizontal Quick Filter Bar (Includes Date Range)

private struct GlobalQuickFilterBar: View {
    @ObservedObject var model: GlobalSearchModel
    @State private var showCustomDatePopover = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                togglePill("Unread", icon: "circle.inset.filled", isOn: binding(\.unreadOnly))
                togglePill("Attachment", icon: "paperclip", isOn: binding(\.hasAttachmentOnly))
                togglePill("Starred", icon: "star.fill", isOn: binding(\.starredOnly))
                togglePill("Sent", icon: "paperplane", isOn: sentBinding)
                junkScopeControl

                Divider().frame(height: 14)

                dateFilterControl

                if model.criteria.hasActiveFilters {
                    Button("Reset") { model.resetFilters() }
                        .font(.caption)
                        .buttonStyle(.link)
                        .padding(.leading, 2)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
    }

    private func binding(_ keyPath: WritableKeyPath<GlobalSearchCriteria, Bool>) -> Binding<Bool> {
        Binding(
            get: { model.criteria[keyPath: keyPath] },
            set: { newValue in
                model.criteria[keyPath: keyPath] = newValue
                model.filtersChanged()
            }
        )
    }

    private var sentBinding: Binding<Bool> {
        Binding(
            get: { model.criteria.sentOnly },
            set: { newValue in
                model.criteria.sentOnly = newValue
                if newValue && model.criteria.junkScope == .only {
                    model.criteria.junkScope = .exclude
                }
                model.filtersChanged()
            }
        )
    }

    private var junkScopeControl: some View {
        let scope = model.criteria.junkScope
        let active = scope != .exclude
        let tint: Color = scope == .only ? .orange : .accentColor
        return Menu {
            ForEach(GlobalSearchJunkScope.allCases) { option in
                Button {
                    model.criteria.junkScope = option
                    if option == .only {
                        model.criteria.sentOnly = false
                    }
                    model.filtersChanged()
                } label: {
                    HStack {
                        Label(option.rawValue, systemImage: option.systemImage)
                        if scope == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: scope.systemImage).font(.caption2)
                Text(scope.pillTitle).font(.caption.weight(active ? .semibold : .regular))
            }
            .foregroundStyle(active ? .white : .primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(active ? tint : Color.secondary.opacity(0.14), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Filter Spam & Trash scope")
    }

    private func togglePill(_ title: String, icon: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.caption2)
                Text(title).font(.caption.weight(isOn.wrappedValue ? .semibold : .regular))
            }
            .foregroundStyle(isOn.wrappedValue ? .white : .primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(isOn.wrappedValue ? Color.accentColor : Color.secondary.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var dateFilterControl: some View {
        let active = model.criteria.dateMode != .any
        return HStack(spacing: 4) {
            Menu {
                ForEach(GlobalSearchDateMode.allCases) { mode in
                    Button {
                        model.criteria.dateMode = mode
                        if mode == .custom {
                            showCustomDatePopover = true
                        }
                        model.filtersChanged()
                    } label: {
                        HStack {
                            Text(mode.rawValue)
                            if model.criteria.dateMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "calendar").font(.caption2)
                    Text(dateButtonTitle).font(.caption.weight(active ? .semibold : .regular))
                }
                .foregroundStyle(active ? .white : .primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(active ? Color.accentColor : Color.secondary.opacity(0.14), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .popover(isPresented: $showCustomDatePopover, arrowEdge: .bottom) {
                CustomDateRangePopover(model: model)
            }

            if model.criteria.dateMode == .custom {
                Button {
                    showCustomDatePopover.toggle()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("Edit custom date range")
            }
        }
    }

    private var dateButtonTitle: String {
        switch model.criteria.dateMode {
        case .any: return "Any time"
        case .week: return "Past 7 days"
        case .month: return "Past 30 days"
        case .year: return "Past year"
        case .custom:
            let fmt = Date.FormatStyle().month(.abbreviated).day()
            if model.criteria.useCustomFrom && model.criteria.useCustomTo {
                return "\(model.criteria.customFrom.formatted(fmt))–\(model.criteria.customTo.formatted(fmt))"
            } else if model.criteria.useCustomFrom {
                return "From \(model.criteria.customFrom.formatted(fmt))"
            } else if model.criteria.useCustomTo {
                return "Until \(model.criteria.customTo.formatted(fmt))"
            }
            return "Custom range"
        }
    }
}

private struct CustomDateRangePopover: View {
    @ObservedObject var model: GlobalSearchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Date Range")
                .font(.headline)

            HStack(spacing: 8) {
                Toggle("From", isOn: Binding(
                    get: { model.criteria.useCustomFrom },
                    set: { model.criteria.useCustomFrom = $0; model.filtersChanged() }
                ))
                .toggleStyle(.checkbox)
                .frame(width: 56, alignment: .leading)

                DatePicker("", selection: Binding(
                    get: { model.criteria.customFrom },
                    set: { model.criteria.customFrom = $0; model.filtersChanged() }
                ), displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.compact)
                .disabled(!model.criteria.useCustomFrom)
            }

            HStack(spacing: 8) {
                Toggle("To", isOn: Binding(
                    get: { model.criteria.useCustomTo },
                    set: { model.criteria.useCustomTo = $0; model.filtersChanged() }
                ))
                .toggleStyle(.checkbox)
                .frame(width: 56, alignment: .leading)

                DatePicker("", selection: Binding(
                    get: { model.criteria.customTo },
                    set: { model.criteria.customTo = $0; model.filtersChanged() }
                ), displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.compact)
                .disabled(!model.criteria.useCustomTo)
            }

            HStack {
                Spacer()
                Button("Reset Date") {
                    model.criteria.dateMode = .any
                    model.filtersChanged()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        .padding(14)
        .frame(width: 245)
    }
}

// MARK: - Compact Freshness Info Popover

private struct FreshnessInfoPopover: View {
    let details: [GlobalSearchAccountFreshness]

    private var sortedDetails: [GlobalSearchAccountFreshness] {
        details.sorted { lhs, rhs in
            let lRank = sortRank(lhs)
            let rRank = sortRank(rhs)
            if lRank != rRank { return lRank < rRank }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }
    }

    private func sortRank(_ item: GlobalSearchAccountFreshness) -> Int {
        if item.syncIssue != nil { return 0 }
        if item.syncState == "syncing" || item.syncState == "queued" { return 1 }
        if !item.complete { return 2 }
        if !item.bodiesSearchable { return 3 }
        return 4
    }

    private var summaryLine: String {
        let upToDate = details.filter { $0.complete && $0.syncState == "idle" && $0.syncIssue == nil }.count
        let syncing = details.filter { $0.syncState == "syncing" || $0.syncState == "queued" }.count
        let pending = details.filter { !$0.complete && $0.syncState == "idle" }.count
        var parts: [String] = []
        if upToDate > 0 { parts.append("\(upToDate) up to date") }
        if syncing > 0 { parts.append("\(syncing) syncing") }
        if pending > 0 { parts.append("\(pending) not yet fully synced") }
        return parts.isEmpty ? "Local mail stored on this Mac." : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Local Search Coverage")
                .font(.headline)
            Text(summaryLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(sortedDetails) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle()
                                .fill(statusColor(for: item))
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.label)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Text(statusSummary(for: item))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 320)
        }
        .padding(12)
        .frame(width: 280)
    }

    private func statusColor(for item: GlobalSearchAccountFreshness) -> Color {
        if item.syncIssue != nil { return .red }
        if item.syncState == "syncing" || item.syncState == "queued" { return .blue }
        if !item.complete || !item.bodiesSearchable { return .orange }
        return .green
    }

    private func statusSummary(for item: GlobalSearchAccountFreshness) -> String {
        var parts: [String] = []
        if let issue = item.syncIssue, !issue.isEmpty {
            parts.append("Sync issue")
        } else if item.syncState == "syncing" {
            parts.append("Syncing now")
        } else if item.syncState == "queued" {
            parts.append("Queued for sync")
        } else if item.complete {
            if let syncedAt = item.syncedAt {
                parts.append("Synced \(RelativeDateTimeFormatter().localizedString(for: syncedAt, relativeTo: Date()))")
            } else {
                parts.append("Up to date")
            }
        } else {
            parts.append("Not yet fully synced")
        }
        if !item.bodiesSearchable {
            parts.append("Headers only (body search limited)")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Search Hit Row

private struct SearchHitRow: View {
    let hit: GlobalSearchHitItem
    let accountLabel: String?
    let tagColor: (String) -> TagColor?
    let onToggleStar: () -> Void
    @State private var isHovered = false

    private var message: MailSummary { hit.summary }

    var body: some View {
        let tags = message.tags ?? []
        let folderTitle = message.mailbox.map { ReaderFolders.title(for: $0) }
        let folderKind = message.mailbox.map { MailboxMatcher.kind(ofName: $0) }
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(message.isUnread ? Color.accentColor : Color.clear)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(senderName)
                        .fontWeight(message.isUnread ? .semibold : .regular)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if hit.hasAttachments {
                        Image(systemName: "paperclip")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button(action: onToggleStar) {
                        Image(systemName: message.isStarred ? "star.fill" : "star")
                            .font(.caption)
                            .foregroundStyle(message.isStarred ? .yellow : .secondary)
                    }
                    .buttonStyle(.plain)
                    .opacity(message.isStarred || isHovered ? 1 : 0)
                    .help(message.isStarred ? "Remove Star" : "Star")

                    Text(MailDisplayFormat.listDate(message.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(message.subject.isEmpty ? "(no subject)" : message.subject)
                    .font(.callout)
                    .lineLimit(1)

                if !snippet.isEmpty {
                    Text(snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                if accountLabel != nil || folderTitle != nil || !tags.isEmpty {
                    HStack(spacing: 6) {
                        if let accountLabel {
                            Text(accountLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                                .lineLimit(1)
                        }
                        if let folderTitle {
                            Text(folderTitle)
                                .font(.caption2)
                                .foregroundStyle(folderKind == .spam || folderKind == .trash ? .orange : .secondary)
                                .lineLimit(1)
                        }
                        if !tags.isEmpty {
                            TagChips(names: tags, color: tagColor)
                                .layoutPriority(1)
                        }
                    }
                    .padding(.top, 1)
                }
            }
        }
        .padding(.vertical, 3)
        .onHover { isHovered = $0 }
    }

    private var senderName: String {
        hit.displaySender
    }

    private var snippet: String {
        hit.displaySnippet
    }
}
