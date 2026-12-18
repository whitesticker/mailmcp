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

@MainActor
final class AccountOverviewModel: ObservableObject {
    let account: MailAccount

    @Published private(set) var snapshot: AccountDirectorySnapshot?
    @Published private(set) var isLoading = false
    @Published var filter: AccountOverviewFilter = .all
    @Published var sort: AccountOverviewSort = .mostMail
    @Published var searchText: String = ""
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
    @Published private(set) var isLoadingMessages = false
    @Published var selectedMessageID: String?
    @Published private(set) var backStack: [NavigationLocation] = []
    @Published private(set) var forwardStack: [NavigationLocation] = []

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    let readerModel: MailboxReaderModel

    private weak var appState: AppState?
    private let overrideStore: AccountDirectoryOverrideStore
    private var scanTask: Task<Void, Never>?
    private var cacheDebounceTask: Task<Void, Never>?
    private var messagesTask: Task<Void, Never>?
    private var readerObserver: AnyCancellable?
    private var lastLoadedRevision = -1

    init(account: MailAccount, overrideStore: AccountDirectoryOverrideStore = .shared) {
        self.account = account
        self.overrideStore = overrideStore
        self.readerModel = MailboxReaderModel(accountID: account.id, folder: "", tag: nil, isSearchHost: true)
        self.readerModel.onMutation = { [weak self] mutation in
            self?.handleReaderMutation(mutation)
        }
        self.readerObserver = readerModel.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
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

    var filteredEntries: [AccountDirectoryEntry] {
        guard let entries = snapshot?.entries else { return [] }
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
        return filtered.sorted { lhs, rhs in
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

    var filteredDrilldownMessages: [MailSummary] {
        let q = drilldownQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return drilldownMessages }
        return drilldownMessages.filter { m in
            m.subject.lowercased().contains(q)
                || m.from.lowercased().contains(q)
                || m.to.joined(separator: " ").lowercased().contains(q)
                || m.snippet.lowercased().contains(q)
        }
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
            let messages = await Task.detached(priority: .userInitiated) {
                MailboxCacheStore.shared.directoryMessages(
                    accountID: accountID,
                    accountEmail: accountEmail,
                    addresses: targets,
                    includeSpamAndTrash: includeSpam,
                    limit: 500
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.drilldownMessages = messages
            self.isLoadingMessages = false

            if preserveSelection, let current = self.selectedMessageID,
               messages.contains(where: { $0.id == current }) {
                return
            }
            if let first = messages.first {
                self.selectMessage(first.id)
            } else {
                self.selectMessage(nil)
            }
        }
    }

    private func handleReaderMutation(_ mutation: ReaderMutation) {
        switch mutation {
        case .readChanged(_, let id, let isUnread):
            if let idx = drilldownMessages.firstIndex(where: { $0.id == id }) {
                drilldownMessages[idx].isUnread = isUnread
            }
        case .starChanged(_, let id, let isStarred):
            if let idx = drilldownMessages.firstIndex(where: { $0.id == id }) {
                var labels = drilldownMessages[idx].labels.filter {
                    let l = $0.lowercased()
                    return l != "starred" && l != "\\flagged" && l != "flagged"
                }
                if isStarred { labels.append("STARRED") }
                drilldownMessages[idx].labels = labels
            }
        case .removed(_, let id):
            drilldownMessages.removeAll { $0.id == id }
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


// MARK: - 3-Panel Account Overview (Option A: Directory & Drill-Down in Panel 2, Summary / Pure Reader in Panel 3)

/// Panel 2 content when the Mailbox `Overview` pill is active.
/// Shows the Services & Contacts directory, and drills down in-place into a selected contact's messages
/// so Panel 3 remains a single wide reading pane (strictly 3 panels, never a nested 4th column).
struct AccountOverviewListContent: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: AccountOverviewModel

    var body: some View {
        VStack(spacing: 0) {
            if let entry = model.selectedEntry {
                drilldownPanel2(entry)
            } else {
                directoryPanel2
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { model.start(appState: appState) }
        .onChange(of: appState.cacheRevision) { _, _ in model.cacheDidChange() }
        .onChange(of: model.includeSpamAndTrash) { _, _ in model.refresh() }
    }

    // MARK: Directory Landing in Panel 2

    private var directoryPanel2: some View {
        VStack(spacing: 0) {
            // Compact filter row matching Search/Orders visual grammar
            FlowLayout(spacing: 10) {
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
                        title: filterOptionTitle(model.filter),
                        icon: "line.3.horizontal.decrease",
                        active: model.filter != .all
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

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
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))

            Divider()

            HStack(spacing: 6) {
                if model.canGoBack || model.canGoForward {
                    historyButtons
                }
                let count = model.filteredEntries.count
                Text("\(count.formatted()) \(count == 1 ? "entry" : "entries")")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if model.isLoading {
                    ProgressView().controlSize(.mini)
                }
                if !model.searchText.isEmpty || model.filter != .all || model.sort != .mostMail || model.includeSpamAndTrash {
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
                    "No Matching Entries",
                    systemImage: "magnifyingglass",
                    description: Text("Try clearing your filter or switching categories.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(model.filteredEntries) { entry in
                        OverviewCompactEntryRow(entry: entry) {
                            model.openEntry(entry)
                        }
                        .contextMenu {
                            overrideMenuItems(entry)
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    // MARK: Contact Drill-Down in Panel 2

    private func drilldownPanel2(_ entry: AccountDirectoryEntry) -> some View {
        let messages = model.filteredDrilldownMessages
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    historyButtons
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(entry.displayName)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(entry.kind.title)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(entry.kind == .service ? Color.blue : Color.teal)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background((entry.kind == .service ? Color.blue : Color.teal).opacity(0.12), in: Capsule())
                        }
                        Text(compactDrilldownSubtitle(entry))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    Menu {
                        overrideMenuItems(entry)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Adjust grouping or category")
                }

                if entry.addresses.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            subAddressPill(title: "All (\(entry.totalCount))", selected: model.selectedSubAddress == nil) {
                                model.selectSubAddress(nil)
                            }
                            ForEach(entry.addresses) { addr in
                                subAddressPill(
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
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

            Divider()

            HStack {
                Text("\(messages.count.formatted()) \(messages.count == 1 ? "message" : "messages")")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !model.drilldownQuery.isEmpty {
                    Button("Clear") { model.drilldownQuery = "" }
                        .font(.caption2)
                        .buttonStyle(.link)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            if model.isLoadingMessages && model.drilldownMessages.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if messages.isEmpty {
                ContentUnavailableView("No Messages", systemImage: "envelope")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: Binding(
                    get: { model.selectedMessageID },
                    set: { model.selectMessage($0) }
                )) {
                    ForEach(messages) { summary in
                        OverviewDrilldownMessageRow(summary: summary)
                            .tag(summary.id as String?)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private var historyButtons: some View {
        HStack(spacing: 2) {
            Button {
                model.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(OverviewNavIconButtonStyle())
            .disabled(!model.canGoBack)
            .help("Back (⌘[)")

            Button {
                model.goForward()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(OverviewNavIconButtonStyle())
            .disabled(!model.canGoForward)
            .help("Forward (⌘])")
        }
    }

    private func filterOptionTitle(_ filter: AccountOverviewFilter) -> String {
        guard let summary = model.snapshot?.summary else { return filter.rawValue }
        switch filter {
        case .all: return "All (\(summary.serviceCount + summary.personCount))"
        case .services: return "Services (\(summary.serviceCount))"
        case .people: return "People (\(summary.personCount))"
        }
    }

    private func compactDrilldownSubtitle(_ entry: AccountDirectoryEntry) -> String {
        var parts: [String] = []
        switch entry.grouping {
        case .domain(let domain): parts.append(domain)
        case .address(let email): parts.append(email)
        }
        if let first = entry.firstSeen {
            parts.append("Since \(first.formatted(.dateTime.month(.abbreviated).year()))")
        }
        return parts.joined(separator: " · ")
    }

    private func subAddressPill(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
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
}

private struct OverviewCompactEntryRow: View {
    let entry: AccountDirectoryEntry
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                Circle()
                    .fill((entry.kind == .service ? Color.blue : Color.teal).opacity(0.16))
                    .frame(width: 28, height: 28)
                    .overlay {
                        Text(MailDisplayFormat.initials(entry.displayName))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(entry.kind == .service ? Color.blue : Color.teal)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(entry.displayName)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(entry.totalCount.formatted())
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 5) {
                        Text(subtitleText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if let last = entry.lastSeen {
                            Text(MailDisplayFormat.listDate(last))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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

private struct OverviewDrilldownMessageRow: View {
    let summary: MailSummary

    var body: some View {
        let sender = MailDisplayFormat.address(summary.from)
        let isSent = summary.mailboxKind == "sent"
        let displayParty: String = {
            if isSent, let firstTo = summary.to.first {
                return "To: \(MailDisplayFormat.address(firstTo).name)"
            }
            return sender.name
        }()
        let preview = MailDisplayFormat.preview(snippet: summary.snippet, subject: summary.subject)

        HStack(alignment: .top, spacing: 8) {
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

/// Panel 3 content when the Mailbox `Overview` pill is active:
/// Account summary dashboard on landing, or pure `MessageReadingPane` with unified 6-action toolbar when drilled into a contact.
struct AccountOverviewDetailContent: View {
    let account: MailAccount
    @ObservedObject var model: AccountOverviewModel

    var body: some View {
        Group {
            if model.selectedEntry != nil {
                MessageReadingPane(model: model.readerModel)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .toolbar { ReaderToolbar(model: model.readerModel) }
                    .modifier(ReaderAlerts(model: model.readerModel))
            } else {
                overviewSummaryDashboard
                    .toolbar { EmptyDetailToolbarAnchor() }
            }
        }
        .background(
            OverviewNavigationMonitor(
                onBack: { model.goBack() },
                onForward: { model.goForward() }
            )
        )
        .background {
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
    }

    @ViewBuilder
    private var overviewSummaryDashboard: some View {
        if let summary = model.snapshot?.summary, summary.totalMessages > 0 {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(account.displayName.isEmpty ? account.email : account.displayName)
                            .font(.title2.weight(.semibold))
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
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Top Services")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            FlowLayout(spacing: 8) {
                                ForEach(summary.topServices) { service in
                                    Button {
                                        model.openEntry(service)
                                    } label: {
                                        HStack(spacing: 6) {
                                            Text(service.displayName)
                                                .font(.callout.weight(.medium))
                                            Text(service.totalCount.formatted())
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                        .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 1))
                                    }
                                    .buttonStyle(.plain)
                                    .help("\(service.domain) — \(service.totalCount) messages")
                                }
                            }
                        }
                    }

                    Text("Select a service or contact on the left to inspect its messages.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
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
