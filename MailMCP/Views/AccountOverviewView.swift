import AppKit
import Combine
import SwiftUI

enum AccountOverviewFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case services = "Services"
    case people = "People"

    var id: String { rawValue }
}

enum AccountOverviewSort: String, CaseIterable, Identifiable {
    case mostMail = "Most Mail"
    case mostRecent = "Most Recent"
    case firstSeen = "First Seen"
    case name = "Name / Domain"

    var id: String { rawValue }
}

enum OverviewListSelection: Hashable {
    case summary
    case entry(String)
}

/// Precomputed row data for an entity's message list so scrolling never runs regexes or address parsing.
struct OverviewMessageItem: Identifiable, Equatable, Sendable {
    let summary: MailSummary
    let displayParty: String
    let displaySnippet: String
    let folderTitle: String?

    var id: String { summary.id }

    init(summary: MailSummary) {
        self.summary = summary
        let isSent = summary.mailboxKind == "sent"
        if isSent, let firstTo = summary.to.first {
            self.displayParty = "To: \(Self.parsedName(from: firstTo))"
        } else {
            self.displayParty = Self.parsedName(from: summary.from)
        }
        self.displaySnippet = Self.cleanPreview(snippet: summary.snippet, subject: summary.subject)
        if let box = summary.mailbox, !box.isEmpty {
            self.folderTitle = Self.folderTitle(for: box)
        } else {
            self.folderTitle = nil
        }
    }

    private static func parsedName(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close {
            let email = trimmed[trimmed.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            let name = trimmed[..<open].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            return name.isEmpty ? email : name
        }
        return trimmed.isEmpty ? "(unknown)" : trimmed
    }

    private static func cleanPreview(snippet: String, subject: String) -> String {
        let text = MailText.cleanSnippet(snippet)
        let title = subject.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !title.isEmpty,
              let range = text.range(of: title, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) else {
            return text
        }
        let rest = text[range.upperBound...].drop { " -–—:|·.!".contains($0) }
        return rest.count < 3 ? "" : String(rest)
    }

    private static func folderTitle(for name: String) -> String {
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
}

/// Hosts the active `AccountOverviewModel` when an account's `Overview` item is selected in Panel 1.
@MainActor
final class ActiveOverviewCoordinator: ObservableObject {
    @Published private(set) var model: AccountOverviewModel?
    private var activeAccountID: UUID?

    func activate(account: MailAccount, appState: AppState) {
        if activeAccountID == account.id, let existing = model {
            existing.start(appState: appState)
            return
        }
        activeAccountID = account.id
        let fresh = AccountOverviewModel(account: account, autoLoadReader: false)
        model = fresh
        fresh.start(appState: appState)
    }

    func deactivate() {
        model = nil
        activeAccountID = nil
    }

    func cacheDidChange() {
        model?.cacheDidChange()
    }
}

@MainActor
final class AccountOverviewModel: ObservableObject {
    let account: MailAccount

    @Published private(set) var snapshot: AccountDirectorySnapshot? {
        didSet { recomputeFilteredEntries() }
    }
    @Published private(set) var filteredEntries: [AccountDirectoryEntry] = []
    @Published private(set) var isLoading = false
    @Published var filter: AccountOverviewFilter = .all {
        didSet { if filter != oldValue { recomputeFilteredEntries() } }
    }
    @Published var sort: AccountOverviewSort = .mostMail {
        didSet { if sort != oldValue { recomputeFilteredEntries() } }
    }
    @Published var searchText: String = "" {
        didSet { if searchText != oldValue { recomputeFilteredEntries() } }
    }
    @Published var drilldownQuery: String = ""
    @Published var includeSpamAndTrash: Bool = false

    // Drill-down & back/forward navigation state
    enum NavigationLocation: Equatable {
        case overview
        case entry(id: String, subAddress: String?)
    }

    @Published private(set) var selectedEntry: AccountDirectoryEntry?
    @Published var selectedSubAddress: String?
    @Published private(set) var drilldownMessages: [MailSummary] = []
    @Published private(set) var drilldownItems: [OverviewMessageItem] = []
    @Published private(set) var isLoadingMessages = false
    @Published var selectedMessageID: String?
    @Published private(set) var backStack: [NavigationLocation] = []
    @Published private(set) var forwardStack: [NavigationLocation] = []

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    var listSelection: OverviewListSelection {
        selectedEntry.map { .entry($0.id) } ?? .summary
    }

    func selectListItem(_ selection: OverviewListSelection) {
        switch selection {
        case .summary:
            if selectedEntry != nil { exitDrilldown() }
        case .entry(let id):
            if selectedEntry?.id == id { return }
            if let entry = snapshot?.entries.first(where: { $0.id == id }) {
                openEntry(entry)
            }
        }
    }

    func openInNewWindow(_ summary: MailSummary) {
        guard let appState else { return }
        let link = MessageLink(accountID: account.id, messageID: summary.id)
        if let openStandalone = appState.standaloneMessageOpener {
            openStandalone(link)
        } else {
            StandaloneMessageWindowController.shared.open(link: link, appState: appState)
        }
    }

    func openInNewWindow(messageID: String) {
        guard let summary = drilldownMessages.first(where: { $0.id == messageID }) else { return }
        openInNewWindow(summary)
    }

    func openInMailbox(_ summary: MailSummary) {
        guard let appState else { return }
        let folder = summary.mailbox ?? "INBOX"
        let loaded = readerModel.openMessage?.id == summary.id ? readerModel.openMessage : nil
        appState.messageOpenRequest = MessageOpenRequest(
            accountID: account.id,
            folder: folder,
            messageID: summary.id,
            message: loaded,
            error: nil
        )
    }

    let readerModel: MailboxReaderModel

    private let autoLoadReader: Bool
    private weak var appState: AppState?
    private let overrideStore: AccountDirectoryOverrideStore
    private var scanTask: Task<Void, Never>?
    private var cacheDebounceTask: Task<Void, Never>?
    private var messagesTask: Task<Void, Never>?
    private var lastLoadedRevision = -1

    init(
        account: MailAccount,
        overrideStore: AccountDirectoryOverrideStore = .shared,
        autoLoadReader: Bool = true
    ) {
        self.account = account
        self.overrideStore = overrideStore
        self.autoLoadReader = autoLoadReader
        self.readerModel = MailboxReaderModel(accountID: account.id, folder: "", tag: nil, isSearchHost: true)
        self.readerModel.onMutation = { [weak self] mutation in
            self?.handleReaderMutation(mutation)
        }
    }

    func start(appState: AppState) {
        self.appState = appState
        if snapshot == nil || lastLoadedRevision != appState.cacheRevision {
            refresh()
        }
    }

    func cacheDidChange() {
        guard let appState else { return }
        guard lastLoadedRevision != appState.cacheRevision else { return }
        cacheDebounceTask?.cancel()
        cacheDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self else { return }
            self.refresh()
        }
    }

    func refresh() {
        scanTask?.cancel()
        let accountID = account.id
        let accountEmail = account.email
        let includeSpam = includeSpamAndTrash
        let store = overrideStore
        let rev = appState?.cacheRevision ?? -1
        isLoading = true

        scanTask = Task { [weak self] in
            let built: AccountDirectorySnapshot = await Task.detached(priority: .userInitiated) {
                let rows = MailboxCacheStore.shared.directoryMessageRows(
                    accountID: accountID,
                    includeSpamAndTrash: includeSpam
                )
                let overrides = store.load()
                return AccountDirectoryEngine.build(
                    accountEmail: accountEmail,
                    rows: rows,
                    overrides: overrides,
                    includeSpamAndTrash: includeSpam
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.snapshot = built
            self.lastLoadedRevision = rev
            self.isLoading = false

            if let current = self.selectedEntry {
                if let updated = built.entries.first(where: { $0.id == current.id }) {
                    self.selectedEntry = updated
                    if let sub = self.selectedSubAddress, !updated.addressSet.contains(sub) {
                        self.selectedSubAddress = nil
                    }
                    self.loadDrilldownMessages(preserveSelection: true)
                } else {
                    self.exitDrilldown()
                }
            }
        }
    }

    private func recomputeFilteredEntries() {
        guard let entries = snapshot?.entries else {
            if !filteredEntries.isEmpty { filteredEntries = [] }
            return
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = entries.filter { entry in
            switch filter {
            case .all: break
            case .services: if entry.kind != .service { return false }
            case .people: if entry.kind != .person { return false }
            }
            guard !query.isEmpty else { return true }
            if entry.displayName.lowercased().contains(query) || entry.domain.lowercased().contains(query) {
                return true
            }
            return entry.addresses.contains {
                $0.email.lowercased().contains(query) || $0.displayName.lowercased().contains(query)
            }
        }
        let sorted = filtered.sorted { lhs, rhs in
            switch sort {
            case .mostMail:
                if lhs.totalCount != rhs.totalCount { return lhs.totalCount > rhs.totalCount }
                return (lhs.lastSeen ?? .distantPast) > (rhs.lastSeen ?? .distantPast)
            case .mostRecent:
                let ld = lhs.lastSeen ?? .distantPast
                let rd = rhs.lastSeen ?? .distantPast
                if ld != rd { return ld > rd }
                return lhs.totalCount > rhs.totalCount
            case .firstSeen:
                let ld = lhs.firstSeen ?? .distantFuture
                let rd = rhs.firstSeen ?? .distantFuture
                if ld != rd { return ld < rd }
                return lhs.totalCount > rhs.totalCount
            case .name:
                let cmp = lhs.displayName.localizedStandardCompare(rhs.displayName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.domain.localizedStandardCompare(rhs.domain) == .orderedAscending
            }
        }
        if sorted != filteredEntries {
            filteredEntries = sorted
        }
    }

    // MARK: - Manual Overrides

    func splitDomainByAddress(_ entry: AccountDirectoryEntry) {
        overrideStore.setDomainGrouping(.splitByAddress, for: entry.domain)
        refresh()
    }

    func groupDomainAsService(_ entry: AccountDirectoryEntry) {
        overrideStore.setDomainGrouping(.groupByDomain, for: entry.domain)
        refresh()
    }

    func setKind(_ kind: AccountDirectoryKind, for entry: AccountDirectoryEntry) {
        overrideStore.setKindOverride(kind, for: entry.id)
        refresh()
    }

    func resetOverrides(for entry: AccountDirectoryEntry) {
        overrideStore.resetEntry(entryID: entry.id, domain: entry.domain)
        refresh()
    }

    // MARK: - Drill-down & Navigation History

    private var currentLocation: NavigationLocation {
        if let entry = selectedEntry {
            return .entry(id: entry.id, subAddress: selectedSubAddress)
        }
        return .overview
    }

    func openEntry(_ entry: AccountDirectoryEntry, subAddress: String? = nil) {
        let target = NavigationLocation.entry(id: entry.id, subAddress: subAddress)
        if currentLocation != target {
            backStack.append(currentLocation)
            forwardStack.removeAll()
        }
        applyLocation(target, resolvedEntry: entry)
    }

    func exitDrilldown() {
        guard selectedEntry != nil else { return }
        backStack.append(currentLocation)
        forwardStack.removeAll()
        applyLocation(.overview)
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(currentLocation)
        applyLocation(previous)
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(currentLocation)
        applyLocation(next)
    }

    private func applyLocation(_ location: NavigationLocation, resolvedEntry: AccountDirectoryEntry? = nil) {
        switch location {
        case .overview:
            messagesTask?.cancel()
            selectedEntry = nil
            selectedSubAddress = nil
            drilldownMessages = []
            drilldownItems = []
            selectedMessageID = nil
            readerModel.select(nil)
        case .entry(let id, let subAddress):
            guard let entry = resolvedEntry ?? snapshot?.entries.first(where: { $0.id == id }) else {
                applyLocation(.overview)
                return
            }
            selectedEntry = entry
            selectedSubAddress = subAddress.flatMap { entry.addressSet.contains($0) ? $0 : nil }
            drilldownQuery = ""
            selectedMessageID = nil
            readerModel.select(nil)
            loadDrilldownMessages(preserveSelection: false)
        }
    }

    var filteredDrilldownItems: [OverviewMessageItem] {
        let q = drilldownQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return drilldownItems }
        return drilldownItems.filter { item in
            let m = item.summary
            return m.subject.lowercased().contains(q)
                || m.from.lowercased().contains(q)
                || m.to.joined(separator: " ").lowercased().contains(q)
                || m.snippet.lowercased().contains(q)
        }
    }

    var filteredDrilldownMessages: [MailSummary] {
        filteredDrilldownItems.map(\.summary)
    }

    func selectSubAddress(_ email: String?) {
        selectedSubAddress = email
        loadDrilldownMessages(preserveSelection: false)
    }

    func selectMessage(_ id: String?) {
        selectedMessageID = id
        guard let id, let appState,
              let summary = drilldownMessages.first(where: { $0.id == id }) else {
            readerModel.select(nil)
            return
        }
        readerModel.openSearchSummary(summary, appState: appState)
    }

    private func loadDrilldownMessages(preserveSelection: Bool) {
        guard let entry = selectedEntry else { return }
        messagesTask?.cancel()
        let accountID = account.id
        let accountEmail = account.email
        let includeSpam = includeSpamAndTrash
        let targets: Set<String> = selectedSubAddress.map { [$0] } ?? entry.addressSet
        isLoadingMessages = true

        messagesTask = Task { [weak self] in
            let (messages, items): ([MailSummary], [OverviewMessageItem]) = await Task.detached(priority: .userInitiated) {
                let fetched = MailboxCacheStore.shared.directoryMessages(
                    accountID: accountID,
                    accountEmail: accountEmail,
                    addresses: targets,
                    includeSpamAndTrash: includeSpam,
                    limit: 500
                )
                return (fetched, fetched.map(OverviewMessageItem.init))
            }.value
            guard !Task.isCancelled, let self else { return }
            self.drilldownMessages = messages
            self.drilldownItems = items
            self.isLoadingMessages = false

            if preserveSelection, let current = self.selectedMessageID,
               messages.contains(where: { $0.id == current }) {
                return
            }
            if self.autoLoadReader {
                if let first = messages.first {
                    self.selectMessage(first.id)
                } else {
                    self.selectMessage(nil)
                }
            } else {
                self.selectedMessageID = nil
            }
        }
    }

    private func handleReaderMutation(_ mutation: ReaderMutation) {
        switch mutation {
        case .readChanged(_, let id, let isUnread):
            if let idx = drilldownMessages.firstIndex(where: { $0.id == id }) {
                drilldownMessages[idx].isUnread = isUnread
                drilldownItems[idx] = OverviewMessageItem(summary: drilldownMessages[idx])
            }
        case .starChanged(_, let id, let isStarred):
            if let idx = drilldownMessages.firstIndex(where: { $0.id == id }) {
                var labels = drilldownMessages[idx].labels.filter {
                    let l = $0.lowercased()
                    return l != "starred" && l != "\\flagged" && l != "flagged"
                }
                if isStarred { labels.append("STARRED") }
                drilldownMessages[idx].labels = labels
                drilldownItems[idx] = OverviewMessageItem(summary: drilldownMessages[idx])
            }
        case .removed(_, let id):
            drilldownMessages.removeAll { $0.id == id }
            drilldownItems.removeAll { $0.id == id }
            if selectedMessageID == id {
                selectMessage(drilldownMessages.first?.id)
            }
        case .tagsChanged:
            break
        }
    }
}

struct AccountOverviewView: View {
    @EnvironmentObject private var appState: AppState
    let account: MailAccount
    @StateObject private var model: AccountOverviewModel
    @AppStorage("MailMCP.overviewListWidth") private var listWidth: Double = 320

    init(account: MailAccount) {
        self.account = account
        _model = StateObject(wrappedValue: AccountOverviewModel(account: account))
    }

    var body: some View {
        Group {
            if let entry = model.selectedEntry {
                drilldownView(entry)
            } else {
                overviewLandingView
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            OverviewNavigationMonitor(
                onBack: { model.goBack() },
                onForward: { model.goForward() }
            )
        )
        .background {
            // Hidden shortcut responders so ⌘[ / ⌘] work everywhere inside Overview and drill-down.
            Group {
                Button("") { model.goBack() }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(!model.canGoBack)
                Button("") { model.goForward() }
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(!model.canGoForward)
            }
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
        .onAppear { model.start(appState: appState) }
        .onChange(of: appState.cacheRevision) { _, _ in model.cacheDidChange() }
        .onChange(of: model.includeSpamAndTrash) { _, _ in model.refresh() }
    }

    // MARK: - Overview Landing

    private var overviewLandingView: some View {
        VStack(spacing: 0) {
            if let summary = model.snapshot?.summary {
                summaryHeader(summary)
                Divider()
            }

            controlsBar
            Divider()

            if model.isLoading && model.snapshot == nil {
                ProgressView("Analyzing cached mailbox…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snapshot = model.snapshot, snapshot.summary.totalMessages == 0 {
                ContentUnavailableView(
                    "No Cached Mail Yet",
                    systemImage: "chart.bar.doc.horizontal",
                    description: Text("Sync this mailbox to see the services and contacts it interacts with.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.filteredEntries.isEmpty {
                ContentUnavailableView(
                    "No Matching Services or Contacts",
                    systemImage: "magnifyingglass",
                    description: Text("Try clearing your search or switching filters.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                directoryTable
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func summaryHeader(_ summary: AccountDirectorySummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                if model.canGoBack || model.canGoForward {
                    historyNavButtons
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.displayName.isEmpty ? account.email : account.displayName)
                        .font(.title2.weight(.semibold))
                    Text(purposeSentence(summary))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                if model.isLoading {
                    ProgressView().controlSize(.small)
                }
            }

            HStack(spacing: 10) {
                metricCard(title: "Services", value: summary.serviceCount.formatted(), icon: "building.2", tint: .blue)
                metricCard(title: "Contacts", value: summary.personCount.formatted(), icon: "person.2", tint: .teal)
                metricCard(title: "Messages", value: summary.totalMessages.formatted(), icon: "envelope", tint: .indigo)
                metricCard(title: "Active Span", value: spanText(summary), icon: "calendar", tint: .orange)
            }

            if !summary.topServices.isEmpty {
                HStack(alignment: .center, spacing: 6) {
                    Text("Top services:")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(summary.topServices) { service in
                                Button {
                                    model.openEntry(service)
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(service.displayName)
                                            .font(.caption.weight(.medium))
                                        Text(service.totalCount.formatted())
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                    .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                                .help("\(service.domain) — \(service.totalCount) messages")
                            }
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .clipped()
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    private func purposeSentence(_ summary: AccountDirectorySummary) -> String {
        let servicesPart = "\(summary.serviceCount.formatted()) service\(summary.serviceCount == 1 ? "" : "s")"
        let peoplePart = "\(summary.personCount.formatted()) contact\(summary.personCount == 1 ? "" : "s")"
        let msgPart = "\(summary.totalMessages.formatted()) message\(summary.totalMessages == 1 ? "" : "s")"
        if let earliest = summary.earliestDate {
            let since = earliest.formatted(.dateTime.month(.abbreviated).year())
            return "Interacts with \(servicesPart) and \(peoplePart) across \(msgPart) since \(since)."
        }
        return "Interacts with \(servicesPart) and \(peoplePart) across \(msgPart)."
    }

    private func spanText(_ summary: AccountDirectorySummary) -> String {
        guard let earliest = summary.earliestDate, let latest = summary.latestDate else { return "—" }
        let start = earliest.formatted(.dateTime.month(.abbreviated).year())
        let end = latest.formatted(.dateTime.month(.abbreviated).year())
        return start == end ? start : "\(start) – \(end)"
    }

    private func metricCard(title: String, value: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(value)
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    private var controlsBar: some View {
        HStack(spacing: 10) {
            Picker("Filter", selection: $model.filter) {
                ForEach(AccountOverviewFilter.allCases) { item in
                    Text(filterTitle(item)).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 260)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Filter by name, domain, or address…", text: $model.searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !model.searchText.isEmpty {
                    Button {
                        model.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.primary.opacity(0.12), lineWidth: 1))
            .frame(minWidth: 180, maxWidth: 320)

            Spacer(minLength: 4)

            Toggle("Spam & Trash", isOn: $model.includeSpamAndTrash)
                .toggleStyle(.checkbox)
                .font(.caption)
                .help("Include messages currently in Spam or Trash")

            Picker("Sort", selection: $model.sort) {
                ForEach(AccountOverviewSort.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .labelsHidden()
            .frame(width: 132)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    private func filterTitle(_ filter: AccountOverviewFilter) -> String {
        guard let summary = model.snapshot?.summary else { return filter.rawValue }
        switch filter {
        case .all: return "All (\(summary.serviceCount + summary.personCount))"
        case .services: return "Services (\(summary.serviceCount))"
        case .people: return "People (\(summary.personCount))"
        }
    }

    private var directoryTable: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Service / Contact")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Type")
                    .frame(width: 72, alignment: .leading)
                Text("First Seen")
                    .frame(width: 94, alignment: .trailing)
                Text("Most Recent")
                    .frame(width: 106, alignment: .trailing)
                Text("Messages")
                    .frame(width: 92, alignment: .trailing)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .padding(.vertical, 7)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

            Divider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.filteredEntries) { entry in
                        OverviewEntryRow(
                            entry: entry,
                            onSelect: { model.openEntry(entry) },
                            onSplitDomain: { model.splitDomainByAddress(entry) },
                            onGroupDomain: { model.groupDomainAsService(entry) },
                            onSetKind: { model.setKind($0, for: entry) },
                            onReset: { model.resetOverrides(for: entry) }
                        )
                        Divider().padding(.leading, 56)
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    // MARK: - Drill-down View

    private func drilldownView(_ entry: AccountDirectoryEntry) -> some View {
        VStack(spacing: 0) {
            drilldownHeader(entry)
            Divider()
            HStack(spacing: 0) {
                drilldownMessageList
                    .frame(width: listWidth)
                ColumnResizeHandle(width: $listWidth, range: 240...460)
                MessageReadingPane(model: model.readerModel)
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .toolbar {
            ReaderToolbar(model: model.readerModel)
        }
    }

    private var historyNavButtons: some View {
        HStack(spacing: 2) {
            Button {
                model.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(OverviewNavIconButtonStyle())
            .disabled(!model.canGoBack)
            .help("Back (⌘[)")
            .accessibilityLabel("Back")

            Button {
                model.goForward()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(OverviewNavIconButtonStyle())
            .disabled(!model.canGoForward)
            .help("Forward (⌘])")
            .accessibilityLabel("Forward")
        }
    }

    private func drilldownHeader(_ entry: AccountDirectoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                historyNavButtons

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(entry.displayName)
                            .font(.headline)
                            .lineLimit(1)
                        Text(entry.kind.title)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(entry.kind == .service ? Color.blue : Color.teal)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background((entry.kind == .service ? Color.blue : Color.teal).opacity(0.12), in: Capsule())
                        if entry.isManuallyOverridden {
                            Text("Custom")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                        }
                    }
                    Text(drilldownSubtitle(entry))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Menu {
                    overrideMenuItems(entry)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Adjust grouping or category")
            }

            if entry.addresses.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        subAddressChip(title: "All (\(entry.totalCount))", selected: model.selectedSubAddress == nil) {
                            model.selectSubAddress(nil)
                        }
                        ForEach(entry.addresses) { addr in
                            subAddressChip(
                                title: "\(addr.email) (\(addr.totalCount))",
                                selected: model.selectedSubAddress == addr.email
                            ) {
                                model.selectSubAddress(addr.email)
                            }
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity)
                .clipped()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func drilldownSubtitle(_ entry: AccountDirectoryEntry) -> String {
        var parts: [String] = []
        switch entry.grouping {
        case .domain(let domain): parts.append(domain)
        case .address(let email): parts.append(email)
        }
        parts.append("\(entry.totalCount.formatted()) message\(entry.totalCount == 1 ? "" : "s")")
        if entry.sentCount > 0 {
            parts.append("\(entry.receivedCount) received · \(entry.sentCount) sent")
        }
        if let first = entry.firstSeen {
            parts.append("First \(first.formatted(.dateTime.month(.abbreviated).day().year()))")
        }
        if let last = entry.lastSeen {
            parts.append("Last \(last.formatted(.dateTime.month(.abbreviated).day().year()))")
        }
        return parts.joined(separator: " · ")
    }

    private func subAddressChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    selected ? Color.accentColor : Color.primary.opacity(0.07),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func overrideMenuItems(_ entry: AccountDirectoryEntry) -> some View {
        switch entry.grouping {
        case .domain(let domain):
            Button("Split \(domain) into individual contacts") {
                model.splitDomainByAddress(entry)
            }
        case .address:
            Button("Group all \(entry.domain) addresses as one service") {
                model.groupDomainAsService(entry)
            }
        }
        Divider()
        if entry.kind == .service {
            Button("Mark as Person") { model.setKind(.person, for: entry) }
        } else {
            Button("Mark as Service") { model.setKind(.service, for: entry) }
        }
        if entry.isManuallyOverridden {
            Divider()
            Button("Reset to automatic") { model.resetOverrides(for: entry) }
        }
    }

    private var drilldownMessageList: some View {
        Group {
            if model.isLoadingMessages && model.drilldownMessages.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.drilldownMessages.isEmpty {
                ContentUnavailableView("No Messages", systemImage: "envelope")
            } else {
                List(selection: Binding(
                    get: { model.selectedMessageID },
                    set: { model.selectMessage($0) }
                )) {
                    ForEach(model.drilldownMessages) { summary in
                        drilldownMessageRow(summary)
                            .tag(summary.id)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func drilldownMessageRow(_ summary: MailSummary) -> some View {
        let sender = MailDisplayFormat.address(summary.from)
        let isSent = summary.mailboxKind == "sent"
        let displayParty: String = {
            if isSent, let firstTo = summary.to.first {
                return "To: \(MailDisplayFormat.address(firstTo).name)"
            }
            return sender.name
        }()
        let preview = MailDisplayFormat.preview(snippet: summary.snippet, subject: summary.subject)

        return HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(summary.isUnread ? Color.accentColor : Color.clear)
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(displayParty)
                        .font(.callout.weight(summary.isUnread ? .semibold : .medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(MailDisplayFormat.listDate(summary.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Text(summary.subject.isEmpty ? "(no subject)" : summary.subject)
                        .font(.callout.weight(summary.isUnread ? .medium : .regular))
                        .lineLimit(1)
                    if let box = summary.mailbox, !box.isEmpty {
                        Text(ReaderFolders.title(for: box))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                }
                if !preview.isEmpty {
                    Text(preview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

private struct OverviewEntryRow: View {
    let entry: AccountDirectoryEntry
    let onSelect: () -> Void
    let onSplitDomain: () -> Void
    let onGroupDomain: () -> Void
    let onSetKind: (AccountDirectoryKind) -> Void
    let onReset: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                monogramBadge

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(entry.displayName)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if entry.isManuallyOverridden {
                            Text("Custom")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                        }
                    }
                    HStack(spacing: 5) {
                        Text(subtitleText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if entry.addresses.count > 1 {
                            Text("· \(entry.addresses.count) addresses")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(entry.kind.title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(entry.kind == .service ? Color.blue : Color.teal)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background((entry.kind == .service ? Color.blue : Color.teal).opacity(0.11), in: Capsule())
                    .frame(width: 72, alignment: .leading)

                Text(dateText(entry.firstSeen))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 94, alignment: .trailing)

                Text(recentDateText(entry.lastSeen))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 106, alignment: .trailing)

                VStack(alignment: .trailing, spacing: 1) {
                    Text(entry.totalCount.formatted())
                        .font(.callout.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                    if entry.sentCount > 0 {
                        Text("↓\(entry.receivedCount) ↑\(entry.sentCount)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 92, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(hovered ? Color.primary.opacity(0.05) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .contextMenu {
            switch entry.grouping {
            case .domain(let domain):
                Button("Split \(domain) into individual contacts", action: onSplitDomain)
            case .address:
                Button("Group all \(entry.domain) addresses as one service", action: onGroupDomain)
            }
            Divider()
            if entry.kind == .service {
                Button("Mark as Person") { onSetKind(.person) }
            } else {
                Button("Mark as Service") { onSetKind(.service) }
            }
            if entry.isManuallyOverridden {
                Divider()
                Button("Reset to automatic", action: onReset)
            }
        }
    }

    private var subtitleText: String {
        switch entry.grouping {
        case .domain(let domain):
            return domain
        case .address(let email):
            return email
        }
    }

    private var monogramBadge: some View {
        let color = badgeColor
        return Text(MailDisplayFormat.initials(entry.displayName))
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(
                RoundedRectangle(cornerRadius: entry.kind == .service ? 7 : 14, style: .continuous)
                    .fill(color.gradient)
            )
    }

    private var badgeColor: Color {
        let palette: [Color] = [.blue, .teal, .indigo, .green, .orange, .purple, .pink, .brown]
        let sum = entry.id.lowercased().unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[sum % palette.count]
    }

    private func dateText(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(.dateTime.month(.abbreviated).year())
    }

    private func recentDateText(_ date: Date?) -> String {
        guard let date else { return "—" }
        return MailDisplayFormat.listDate(date)
    }
}

private struct OverviewNavIconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary.opacity(0.35))
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(
                        !isEnabled
                            ? Color.clear
                            : (configuration.isPressed
                                ? Color.primary.opacity(0.14)
                                : (hovered ? Color.primary.opacity(0.08) : Color.clear))
                    )
            )
            .onHover { hovered = $0 }
    }
}

/// Captures mouse Back/Forward side buttons, trackpad swipe gestures, and ⌘← / ⌘→ (outside text fields)
/// for navigating between Account Overview and drill-down views.
private struct OverviewNavigationMonitor: NSViewRepresentable {
    let onBack: () -> Void
    let onForward: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onBack: onBack, onForward: onForward)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.install(in: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onBack = onBack
        context.coordinator.onForward = onForward
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    final class Coordinator {
        var onBack: () -> Void
        var onForward: () -> Void
        private weak var hostView: NSView?
        private var monitor: Any?

        init(onBack: @escaping () -> Void, onForward: @escaping () -> Void) {
            self.onBack = onBack
            self.onForward = onForward
        }

        func install(in view: NSView) {
            hostView = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .swipe, .keyDown]) { [weak self] event in
                guard let self, let window = self.hostView?.window, event.window === window else {
                    return event
                }
                switch event.type {
                case .otherMouseDown:
                    if event.buttonNumber == 3 {
                        self.onBack()
                        return nil
                    } else if event.buttonNumber == 4 {
                        self.onForward()
                        return nil
                    }
                case .swipe:
                    if event.deltaX > 0 {
                        self.onBack()
                        return nil
                    } else if event.deltaX < 0 {
                        self.onForward()
                        return nil
                    }
                case .keyDown:
                    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    let editingText = window.firstResponder is NSTextView
                    if flags == .command, !editingText {
                        if event.keyCode == 123 { // ⌘←
                            self.onBack()
                            return nil
                        } else if event.keyCode == 124 { // ⌘→
                            self.onForward()
                            return nil
                        }
                    }
                default:
                    break
                }
                return event
            }
        }

        func remove() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            remove()
        }
    }
}


// MARK: - Unified 3-Panel Account Overview (Panel 2 Directory List + Panel 3 Summary / Entity Detail + Split Reader)

/// Panel 2 when an account's `Overview` item is selected in Panel 1.
/// Matches `OrdersListColumn` and `GlobalSearchListColumn` with a single header, native selectable list,
/// and a pinned `Summary` row at the top.
struct AccountOverviewListColumn: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: AccountOverviewModel

    private var hasActiveFilters: Bool {
        !model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || model.filter != .all
            || model.sort != .mostMail
            || model.includeSpamAndTrash
    }

    var body: some View {
        let entries = model.filteredEntries
        let summary = model.snapshot?.summary
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                UnifiedPanelSearchBar(
                    text: $model.searchText,
                    placeholder: "Filter services & contacts…"
                )

                FlowLayout(spacing: 10) {
                    categoryDropdown
                    sortDropdown
                    spamDropdown
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))

            Divider()

            HStack(spacing: 6) {
                Text(countBarText(entriesCount: entries.count, summary: summary))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if model.isLoading {
                    ProgressView().controlSize(.mini)
                }
                if hasActiveFilters {
                    Button("Reset") {
                        model.searchText = ""
                        model.filter = .all
                        model.sort = .mostMail
                        model.includeSpamAndTrash = false
                    }
                    .font(.caption2)
                    .buttonStyle(.link)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            if model.isLoading && model.snapshot == nil {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Analyzing cached mailbox…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let summary, summary.totalMessages == 0 {
                ContentUnavailableView(
                    "No Cached Mail Yet",
                    systemImage: "chart.bar.doc.horizontal",
                    description: Text("Sync this mailbox to see the services and contacts it interacts with.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: selectionBinding) {
                    OverviewSummaryListRow(
                        summary: summary,
                        isSelected: model.listSelection == .summary
                    )
                    .tag(OverviewListSelection.summary)

                    if entries.isEmpty {
                        Text("No matching services or contacts.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        Section {
                            ForEach(entries) { entry in
                                OverviewCompactEntryRow(
                                    entry: entry,
                                    isSelected: model.listSelection == .entry(entry.id)
                                )
                                .tag(OverviewListSelection.entry(entry.id))
                                .contextMenu {
                                    OverviewOverrideMenuItems(model: model, entry: entry)
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { model.start(appState: appState) }
        .onChange(of: appState.cacheRevision) { _, _ in model.cacheDidChange() }
        .onChange(of: model.includeSpamAndTrash) { _, _ in model.refresh() }
    }

    private var selectionBinding: Binding<OverviewListSelection?> {
        Binding(
            get: { model.listSelection },
            set: { newValue in
                model.selectListItem(newValue ?? .summary)
            }
        )
    }

    private var categoryDropdown: some View {
        Menu {
            ForEach(AccountOverviewFilter.allCases) { item in
                Button {
                    model.filter = item
                } label: {
                    HStack {
                        Text(filterOptionTitle(item))
                        if model.filter == item { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            PanelDropdownLabel(
                title: model.filter == .all ? "All" : model.filter.rawValue,
                icon: "line.3.horizontal.decrease",
                active: model.filter != .all
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var sortDropdown: some View {
        Menu {
            ForEach(AccountOverviewSort.allCases) { opt in
                Button {
                    model.sort = opt
                } label: {
                    HStack {
                        Text(opt.rawValue)
                        if model.sort == opt { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            PanelDropdownLabel(
                title: model.sort.rawValue,
                icon: "arrow.up.arrow.down",
                active: model.sort != .mostMail
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var spamDropdown: some View {
        Menu {
            Button {
                model.includeSpamAndTrash = false
            } label: {
                HStack {
                    Text("Hide Spam & Trash")
                    if !model.includeSpamAndTrash { Image(systemName: "checkmark") }
                }
            }
            Button {
                model.includeSpamAndTrash = true
            } label: {
                HStack {
                    Text("Include Spam & Trash")
                    if model.includeSpamAndTrash { Image(systemName: "checkmark") }
                }
            }
        } label: {
            PanelDropdownLabel(
                title: model.includeSpamAndTrash ? "Spam: Included" : "Spam: Hidden",
                icon: "exclamationmark.octagon",
                active: model.includeSpamAndTrash,
                activeTint: .orange
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func filterOptionTitle(_ filter: AccountOverviewFilter) -> String {
        guard let summary = model.snapshot?.summary else { return filter.rawValue }
        switch filter {
        case .all: return "All (\(summary.serviceCount + summary.personCount))"
        case .services: return "Services (\(summary.serviceCount))"
        case .people: return "People (\(summary.personCount))"
        }
    }

    private func countBarText(entriesCount: Int, summary: AccountDirectorySummary?) -> String {
        if let summary, model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, model.filter == .all {
            return "\(summary.serviceCount.formatted()) services · \(summary.personCount.formatted()) contacts"
        }
        return "\(entriesCount.formatted()) \(entriesCount == 1 ? "entry" : "entries")"
    }
}

private struct OverviewOverrideMenuItems: View {
    @ObservedObject var model: AccountOverviewModel
    let entry: AccountDirectoryEntry

    var body: some View {
        switch entry.grouping {
        case .domain(let domain):
            Button("Split \(domain) into individual contacts") {
                model.splitDomainByAddress(entry)
            }
        case .address:
            Button("Group all \(entry.domain) addresses as one service") {
                model.groupDomainAsService(entry)
            }
        }
        Divider()
        if entry.kind == .service {
            Button("Mark as Person") { model.setKind(.person, for: entry) }
        } else {
            Button("Mark as Service") { model.setKind(.service, for: entry) }
        }
        if entry.isManuallyOverridden {
            Divider()
            Button("Reset to automatic") { model.resetOverrides(for: entry) }
        }
    }
}

private struct OverviewSummaryListRow: View {
    let summary: AccountDirectorySummary?
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(isSelected ? Color.white.opacity(0.22) : Color.accentColor.opacity(0.14))
                .frame(width: 28, height: 28)
                .overlay {
                    Image(systemName: "chart.bar.doc.horizontal")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text("Account Summary")
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let total = summary?.totalMessages, total > 0 {
                        Text(total.formatted())
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(isSelected ? .white.opacity(0.9) : .secondary)
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        guard let summary else { return "Services, contacts & activity" }
        return "\(summary.serviceCount.formatted()) services · \(summary.personCount.formatted()) contacts"
    }
}

private struct OverviewCompactEntryRow: View {
    let entry: AccountDirectoryEntry
    let isSelected: Bool

    var body: some View {
        let tint: Color = entry.kind == .service ? .blue : .teal
        HStack(spacing: 10) {
            Circle()
                .fill(isSelected ? Color.white.opacity(0.22) : tint.opacity(0.16))
                .frame(width: 28, height: 28)
                .overlay {
                    Text(MailDisplayFormat.initials(entry.displayName))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSelected ? .white : tint)
                }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(entry.displayName)
                        .font(.callout.weight(entry.unreadCount > 0 ? .semibold : .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if entry.unreadCount > 0 {
                        Circle()
                            .fill(isSelected ? Color.white : Color.accentColor)
                            .frame(width: 6, height: 6)
                    }
                    Spacer(minLength: 4)
                    Text(entry.totalCount.formatted())
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(isSelected ? .white.opacity(0.9) : .secondary)
                }
                HStack(spacing: 5) {
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let last = entry.lastSeen {
                        Text(MailDisplayFormat.listDate(last))
                            .font(.caption2)
                            .foregroundStyle(isSelected ? Color.white.opacity(0.75) : Color(nsColor: .tertiaryLabelColor))
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private var subtitleText: String {
        switch entry.grouping {
        case .domain(let domain):
            return entry.addresses.count > 1 ? "\(domain) · \(entry.addresses.count) addresses" : domain
        case .address(let email):
            return email
        }
    }
}

private struct OverviewEntityMessageRow: View {
    let item: OverviewMessageItem
    let isSelected: Bool

    var body: some View {
        let summary = item.summary
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(summary.isUnread ? (isSelected ? Color.white : Color.accentColor) : Color.clear)
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(summary.subject.isEmpty ? "(no subject)" : summary.subject)
                        .font(.callout.weight(summary.isUnread ? .semibold : .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    if let folderTitle = item.folderTitle {
                        Text(folderTitle)
                            .font(.caption2)
                            .foregroundStyle(isSelected ? .white.opacity(0.9) : .secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                isSelected ? Color.white.opacity(0.2) : Color.secondary.opacity(0.12),
                                in: Capsule()
                            )
                    }
                    Text(MailDisplayFormat.listDate(summary.date))
                        .font(.caption)
                        .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                }
                HStack(spacing: 6) {
                    Text(item.displayParty)
                        .font(.caption)
                        .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                        .lineLimit(1)
                    if !item.displaySnippet.isEmpty {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(isSelected ? Color.white.opacity(0.6) : Color(nsColor: .tertiaryLabelColor))
                        Text(item.displaySnippet)
                            .font(.caption)
                            .foregroundStyle(isSelected ? .white.opacity(0.8) : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

/// Panel 3 when an account's `Overview` item is selected in Panel 1:
/// Shows the Account Summary dashboard when `Summary` is selected, or the selected Service/Contact's
/// metadata header and full-height message list (double-click any email to pop open a standalone window).
struct AccountOverviewDetailColumn: View {
    let account: MailAccount
    @ObservedObject var model: AccountOverviewModel

    var body: some View {
        Group {
            if let entry = model.selectedEntry {
                entityDetailColumn(entry)
            } else {
                overviewSummaryDashboard
            }
        }
        .toolbar { EmptyDetailToolbarAnchor() }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Entity Detail + Full-Height Message List (Double-Click Opens Standalone Window)

    private func entityDetailColumn(_ entry: AccountDirectoryEntry) -> some View {
        let items = model.filteredDrilldownItems
        let tint: Color = entry.kind == .service ? .blue : .teal

        return VStack(spacing: 0) {
            // Fixed Entity Header (matches OrdersDetailView typography and actions grammar)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(account.email)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    Text(entry.kind == .service ? entry.domain : entry.primaryAddress)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Menu {
                        OverviewOverrideMenuItems(model: model, entry: entry)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "ellipsis.circle")
                            Text("Actions")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Split/group domain or change Service/Person category")
                }

                HStack(alignment: .center, spacing: 12) {
                    Circle()
                        .fill(tint.opacity(0.16))
                        .frame(width: 36, height: 36)
                        .overlay {
                            Text(MailDisplayFormat.initials(entry.displayName))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(tint)
                        }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(entry.displayName)
                                .font(.title3.bold())
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(entry.kind.title)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(tint)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(tint.opacity(0.14), in: Capsule())
                            if entry.isManuallyOverridden {
                                Text("Custom")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.12), in: Capsule())
                            }
                            Spacer(minLength: 4)
                        }

                        FlowLayout(spacing: 8) {
                            metadataChip("\(entry.receivedCount.formatted()) received", icon: "tray.and.arrow.down")
                            if entry.sentCount > 0 {
                                metadataChip("\(entry.sentCount.formatted()) sent", icon: "paperplane")
                            }
                            if entry.unreadCount > 0 {
                                metadataChip("\(entry.unreadCount.formatted()) unread", icon: "circle.inset.filled", tint: .accentColor)
                            }
                            if let first = entry.firstSeen {
                                Text("Since \(first.formatted(.dateTime.month(.abbreviated).year()))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let last = entry.lastSeen {
                                Text("· Last \(MailDisplayFormat.listDate(last))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if entry.addresses.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            subAddressChip(title: "All (\(entry.totalCount))", selected: model.selectedSubAddress == nil) {
                                model.selectSubAddress(nil)
                            }
                            ForEach(entry.addresses) { addr in
                                subAddressChip(
                                    title: "\(addr.email) (\(addr.totalCount))",
                                    selected: model.selectedSubAddress == addr.email
                                ) {
                                    model.selectSubAddress(addr.email)
                                }
                            }
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .clipped()
                }

                HStack(spacing: 8) {
                    Text("\(items.count.formatted()) \(items.count == 1 ? "message" : "messages")")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("· Double-click to open")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("Filter messages…", text: $model.drilldownQuery)
                            .textFieldStyle(.plain)
                            .font(.caption)
                            .frame(width: 170)
                        if !model.drilldownQuery.isEmpty {
                            Button {
                                model.drilldownQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.primary.opacity(0.1), lineWidth: 1))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor))

            Divider()

            if model.isLoadingMessages && model.drilldownItems.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                ContentUnavailableView(
                    model.drilldownQuery.isEmpty ? "No Messages" : "No Matching Messages",
                    systemImage: model.drilldownQuery.isEmpty ? "envelope" : "magnifyingglass"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $model.selectedMessageID) {
                    ForEach(items) { item in
                        OverviewEntityMessageRow(
                            item: item,
                            isSelected: model.selectedMessageID == item.id
                        )
                        .tag(item.id)
                    }
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: String.self) { ids in
                    if let id = ids.first, let summary = model.drilldownMessages.first(where: { $0.id == id }) {
                        Button("Open in New Window") {
                            model.openInNewWindow(summary)
                        }
                        Button("Open in Mailbox") {
                            model.openInMailbox(summary)
                        }
                    }
                } primaryAction: { ids in
                    if let id = ids.first {
                        model.openInNewWindow(messageID: id)
                    }
                }
            }
        }
    }

    private func metadataChip(_ text: String, icon: String, tint: Color = .secondary) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(text)
                .font(.caption.monospacedDigit())
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private func subAddressChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(selected ? Color.accentColor : Color.primary.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: Account Summary Dashboard

    @ViewBuilder
    private var overviewSummaryDashboard: some View {
        if let summary = model.snapshot?.summary, summary.totalMessages > 0 {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(account.displayName.isEmpty ? account.email : account.displayName)
                            .font(.title2.bold())
                        Text(purposeSentence(summary))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 150), spacing: 10)],
                        spacing: 10
                    ) {
                        metricCard(title: "Services", value: summary.serviceCount.formatted(), icon: "building.2", tint: .blue)
                        metricCard(title: "Contacts", value: summary.personCount.formatted(), icon: "person.2", tint: .teal)
                        metricCard(title: "Messages", value: summary.totalMessages.formatted(), icon: "envelope", tint: .indigo)
                        metricCard(title: "Active Span", value: spanText(summary), icon: "calendar", tint: .orange)
                    }

                    if !summary.topServices.isEmpty {
                        topEntriesSection(title: "Top Services", entries: summary.topServices, tint: .blue)
                    }

                    if !summary.topPeople.isEmpty {
                        topEntriesSection(title: "Top Contacts", entries: summary.topPeople, tint: .teal)
                    }

                    Text("Select any service or contact on the left to inspect its addresses and messages.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(24)
                .frame(maxWidth: 740, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .textBackgroundColor))
        } else if model.isLoading {
            ProgressView("Analyzing cached mailbox…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                "Account Overview",
                systemImage: "chart.bar.doc.horizontal",
                description: Text("Sync this mailbox to explore its services and contacts.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func topEntriesSection(title: String, entries: [AccountDirectoryEntry], tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            FlowLayout(spacing: 8) {
                ForEach(entries) { entry in
                    Button {
                        model.openEntry(entry)
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(tint.opacity(0.18))
                                .frame(width: 18, height: 18)
                                .overlay {
                                    Text(MailDisplayFormat.initials(entry.displayName))
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(tint)
                                }
                            Text(entry.displayName)
                                .font(.callout.weight(.medium))
                            Text(entry.totalCount.formatted())
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 6)
                        .padding(.trailing, 11)
                        .padding(.vertical, 5)
                        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                        .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("\(entry.domain) — \(entry.totalCount.formatted()) messages")
                }
            }
        }
    }

    private func purposeSentence(_ summary: AccountDirectorySummary) -> String {
        let servicesPart = "\(summary.serviceCount.formatted()) service\(summary.serviceCount == 1 ? "" : "s")"
        let peoplePart = "\(summary.personCount.formatted()) contact\(summary.personCount == 1 ? "" : "s")"
        let msgPart = "\(summary.totalMessages.formatted()) message\(summary.totalMessages == 1 ? "" : "s")"
        if let earliest = summary.earliestDate {
            let since = earliest.formatted(.dateTime.month(.abbreviated).year())
            return "Interacts with \(servicesPart) and \(peoplePart) across \(msgPart) since \(since)."
        }
        return "Interacts with \(servicesPart) and \(peoplePart) across \(msgPart)."
    }

    private func spanText(_ summary: AccountDirectorySummary) -> String {
        guard let earliest = summary.earliestDate, let latest = summary.latestDate else { return "—" }
        let start = earliest.formatted(.dateTime.month(.abbreviated).year())
        let end = latest.formatted(.dateTime.month(.abbreviated).year())
        return start == end ? start : "\(start) – \(end)"
    }

    private func metricCard(title: String, value: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.headline.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
