import AppKit
import SwiftUI

/// Configures the sidebar split item once. Re-applying constraints on every SwiftUI update caused AppKit layout-loop crashes.
private struct SidebarConfigurator: NSViewRepresentable {
    let minWidth: CGFloat
    let maxWidth: CGFloat

    final class Coordinator {
        var configured = false
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        configure(from: view, coordinator: context.coordinator, attempts: 10)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private func configure(from view: NSView, coordinator: Coordinator, attempts: Int) {
        DispatchQueue.main.async {
            guard !coordinator.configured else { return }
            var responder: NSResponder? = view
            while let current = responder {
                if let splitVC = current as? NSSplitViewController,
                   let firstItem = splitVC.splitViewItems.first {
                    coordinator.configured = true
                    for item in splitVC.splitViewItems.dropLast() {
                        item.canCollapse = false
                    }
                    firstItem.minimumThickness = minWidth
                    firstItem.maximumThickness = maxWidth
                    if let root = view.window?.contentView {
                        configureAutoHideScrollers(in: root)
                    }
                    return
                }
                responder = current.nextResponder
            }
            if attempts > 0 {
                configure(from: view, coordinator: coordinator, attempts: attempts - 1)
            }
        }
    }

    private func configureAutoHideScrollers(in view: NSView) {
        if let scrollView = view as? NSScrollView {
            scrollView.scrollerStyle = .overlay
            scrollView.autohidesScrollers = true
            scrollView.hasHorizontalScroller = false
        }
        for subview in view.subviews {
            configureAutoHideScrollers(in: subview)
        }
    }
}

/// Holds long-lived tab models without publishing their changes to `ContentView.body`,
/// preventing typing/selection in Search or Orders from invalidating the entire 3-column split view.
@MainActor
private final class ContentPersistentModels: ObservableObject {
    let globalSearch = GlobalSearchModel()
    let orders = OrdersModel()
}

private struct SearchSidebarLabel: View {
    @ObservedObject var model: GlobalSearchModel

    var body: some View {
        Label("Search", systemImage: "magnifyingglass")
            .badge(model.criteria.isEmpty ? 0 : model.totalMatching)
    }
}

private struct OrdersSidebarLabel: View {
    @ObservedObject var model: OrdersModel

    var body: some View {
        Label("Orders", systemImage: "shippingbox")
            .badge(model.activeCount)
    }
}

struct ContentView: View {
    @EnvironmentObject private var appState: AppState
    @State private var selected: ContentSelection?
    @State private var expandedAccounts: Set<UUID> = []
    @State private var settingsItem: SettingsItem = .pane(.safety)
    @State private var mailboxSettingsSection: MailboxSettingsSection = .account
    @State private var pendingID: UUID?
    @State private var renamingTag: TagSummary?
    @State private var deletingTag: TagSummary?
    @State private var sidebarTags: [TagSummary] = []
    @StateObject private var persistentModels = ContentPersistentModels()
    @StateObject private var mailboxCoordinator = ActiveMailboxCoordinator()
    @StateObject private var overviewCoordinator = ActiveOverviewCoordinator()
    @StateObject private var tagCoordinator = ActiveTagCoordinator()

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 8) {
                    Text("MailMCP")
                        .font(.largeTitle.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button {
                        appState.lock()
                    } label: {
                        Image(systemName: "lock")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.primary.opacity(0.06), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Lock all vaults")
                    .accessibilityLabel("Lock")
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 6)
                List(selection: $selected) {
                    Section {
                        SearchSidebarLabel(model: persistentModels.globalSearch)
                            .tag(ContentSelection.search)
                        OrdersSidebarLabel(model: persistentModels.orders)
                            .tag(ContentSelection.orders)
                    }
                    if !appState.pendingSends.isEmpty {
                        Section("Needs confirmation") {
                            Text("\(appState.pendingSends.count) pending send\(appState.pendingSends.count == 1 ? "" : "s")")
                                .tag(ContentSelection.pending)
                        }
                    }
                    SidebarTagSection(tags: sidebarTags, renaming: $renamingTag, deleting: $deletingTag)
                    ForEach(appState.unlockedVaults) { vault in
                        Section(vault.name) {
                            ForEach(vault.accounts) { account in
                                expandableAccountRow(account)
                            }
                            .onMove { offsets, destination in
                                try? appState.moveAccounts(in: vault.id, fromOffsets: offsets, toOffset: destination)
                            }
                        }
                    }
                }
                Divider()
                List(selection: $selected) {
                    Label("Settings", systemImage: "gearshape")
                        .tag(ContentSelection.settings)
                }
                .scrollDisabled(true)
                .frame(height: 44)
                .listStyle(.sidebar)
            }
            .task(id: appState.cacheRevision) {
                let loaded = await Task.detached(priority: .userInitiated) {
                    MailboxCacheStore.$currentReadLane.withValue(.background) {
                        MailboxCacheStore.shared.tagList().filter { $0.messages + $0.conversations > 0 }
                    }
                }.value
                if !Task.isCancelled && loaded != sidebarTags {
                    sidebarTags = loaded
                }
            }
            .modifier(TagManagement(
                renaming: $renamingTag,
                deleting: $deletingTag,
                renamed: { old, new in
                    if case .tag(let shown) = selected, TagName.key(shown) == TagName.key(old) { selected = .tag(new) }
                },
                deleted: { name in
                    if case .tag(let shown) = selected, TagName.key(shown) == TagName.key(name) { selected = nil }
                }
            ))
            .navigationSplitViewColumnWidth(min: 220, ideal: 255, max: 320)
            .background(SidebarConfigurator(minWidth: 220, maxWidth: 320))
            .toolbar(removing: .sidebarToggle)
            .toolbar {
                // Keep a hidden toolbar item so the window never drops its unified toolbar strip.
                EmptyDetailToolbarAnchor()
            }
        } content: {
            Group {
                switch selected {
                case .search:
                    GlobalSearchListColumn(model: persistentModels.globalSearch)
                case .orders:
                    OrdersListColumn(model: persistentModels.orders)
                case .settings:
                    SettingsItemList(item: $settingsItem)
                case .pending:
                    PendingSendsList(selection: $pendingID)
                case .accountOverview(let id):
                    if appState.account(id: id) != nil, let model = overviewCoordinator.model {
                        AccountOverviewListColumn(model: model)
                    } else {
                        Color.clear
                    }
                case .accountSettings:
                    MailboxSettingsListColumn(section: $mailboxSettingsSection)
                case .accountFolder(let id, let folder):
                    if let account = appState.account(id: id), let model = mailboxCoordinator.model {
                        MailboxFolderListColumn(
                            account: account,
                            folder: folder,
                            model: model
                        )
                    } else {
                        Color.clear
                    }
                case .tag:
                    if let model = tagCoordinator.model {
                        TaggedMailListColumn(model: model)
                    } else {
                        Color.clear
                    }
                case nil:
                    Color.clear
                }
            }
            .navigationSplitViewColumnWidth(min: 280, ideal: 350, max: 520)
            .toolbar { ColumnToolbarTitle(title: middleColumnTitle) }
        } detail: {
            Group {
                switch selected {
                case .search:
                    GlobalSearchReadingColumn(model: persistentModels.globalSearch)
                case .orders:
                    OrdersDetailView(model: persistentModels.orders)
                case .settings:
                    SettingsItemDetail(item: settingsItem)
                        .toolbar { EmptyDetailToolbarAnchor() }
                case .pending:
                    PendingSendDetail(selection: pendingID)
                        .toolbar { EmptyDetailToolbarAnchor() }
                case .accountOverview(let id):
                    if let account = appState.account(id: id), let model = overviewCoordinator.model {
                        AccountOverviewDetailColumn(account: account, model: model)
                    } else {
                        placeholder
                            .toolbar { EmptyDetailToolbarAnchor() }
                    }
                case .accountSettings(let id):
                    if let account = appState.account(id: id) {
                        AccountDetailView(account: account, section: mailboxSettingsSection)
                            .id("\(account.id)|settings|\(mailboxSettingsSection.rawValue)")
                            .toolbar { EmptyDetailToolbarAnchor() }
                    } else {
                        placeholder
                            .toolbar { EmptyDetailToolbarAnchor() }
                    }
                case .accountFolder(let id, _):
                    if appState.account(id: id) != nil, let model = mailboxCoordinator.model {
                        MailboxReadingDetailColumn(model: model)
                    } else {
                        placeholder
                            .toolbar { EmptyDetailToolbarAnchor() }
                    }
                case .tag:
                    if let model = tagCoordinator.model {
                        TaggedMailDetailColumn(model: model)
                    } else {
                        placeholder
                            .toolbar { EmptyDetailToolbarAnchor() }
                    }
                case nil:
                    placeholder
                        .toolbar { EmptyDetailToolbarAnchor() }
                }
            }
            .navigationSplitViewColumnWidth(min: 420, ideal: 640)
        }
        .toolbar(removing: .title)
        .onChange(of: selected) { oldValue, newValue in
            if newValue != .settings {
                settingsItem = .pane(.safety)
            }
            if case .accountSettings(let newID) = newValue {
                if case .accountSettings(let oldID) = oldValue, oldID == newID {
                    // Keep section when staying in the same mailbox's settings.
                } else {
                    mailboxSettingsSection = .account
                }
            }
            syncActiveCoordinators()
        }
        .onAppear {
            consumeSettingsRequest()
            consumeSearchRequest()
            consumeAccountRequest()
            consumePendingSendsRequest()
            openPendingMessageLink()
            showRequestedMessage()
            syncActiveCoordinators()
        }
        .onChange(of: appState.cacheRevision) { _, _ in
            mailboxCoordinator.cacheDidChange()
            overviewCoordinator.cacheDidChange()
            tagCoordinator.cacheDidChange()
        }
        .onChange(of: appState.pendingSettingsOpen) { _, _ in consumeSettingsRequest() }
        .onChange(of: appState.pendingSearchOpen) { _, _ in consumeSearchRequest() }
        .onChange(of: appState.pendingAccountID) { _, _ in consumeAccountRequest() }
        .onChange(of: appState.pendingPendingSendsOpen) { _, _ in consumePendingSendsRequest() }
        .onChange(of: appState.pendingMessageLink) { _, _ in openPendingMessageLink() }
        .onChange(of: appState.messageOpenRequest) { _, _ in showRequestedMessage() }
    }

    private func syncActiveCoordinators() {
        switch selected {
        case .accountFolder(let id, let folder):
            tagCoordinator.deactivate()
            overviewCoordinator.deactivate()
            mailboxCoordinator.activate(accountID: id, folder: folder, appState: appState)
        case .accountOverview(let id):
            mailboxCoordinator.deactivate()
            tagCoordinator.deactivate()
            if let account = appState.account(id: id) {
                overviewCoordinator.activate(account: account, appState: appState)
            } else {
                overviewCoordinator.deactivate()
            }
        case .tag(let name):
            mailboxCoordinator.deactivate()
            overviewCoordinator.deactivate()
            tagCoordinator.activate(tag: name, appState: appState)
        default:
            mailboxCoordinator.deactivate()
            overviewCoordinator.deactivate()
            tagCoordinator.deactivate()
        }
    }

    private func openPendingMessageLink() {
        appState.openPendingMessageLink()
    }

    /// Selects the linked message's mailbox and folder; that folder's reader then picks up the request.
    private func showRequestedMessage() {
        guard let request = appState.messageOpenRequest else { return }
        withAnimation(.easeInOut(duration: 0.22)) {
            expandedAccounts.insert(request.accountID)
        }
        let target = ContentSelection.accountFolder(request.accountID, request.folder)
        if selected == target {
            mailboxCoordinator.consumeOpenRequest(appState: appState)
        } else {
            selected = target
        }
    }

    private var middleColumnTitle: String {
        switch selected {
        case .search:
            return "Search"
        case .orders:
            return "Orders"
        case .settings:
            return "Settings"
        case .pending:
            return "Needs Confirmation"
        case .accountFolder(let id, _), .accountOverview(let id), .accountSettings(let id):
            guard let account = appState.account(id: id) else { return "" }
            return account.displayName.isEmpty ? account.email : account.displayName
        case .tag(let name):
            return name
        case nil:
            return ""
        }
    }

    private var placeholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "envelope.open")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            if appState.unlockedVaults.flatMap(\.accounts).isEmpty {
                Text("Add a mailbox to get started.")
                    .foregroundStyle(.secondary)
                Button("Add an Account…") {
                    selected = .settings
                    settingsItem = .addAccount
                }
            } else {
                Text("Select a mailbox.")
                    .foregroundStyle(.secondary)
            }
            if let status = appState.statusMessage {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func consumeSettingsRequest() {
        guard appState.pendingSettingsOpen else { return }
        appState.pendingSettingsOpen = false
        selected = .settings
        if let pane = appState.pendingSettingsPane {
            appState.pendingSettingsPane = nil
            settingsItem = .pane(pane)
        }
    }

    private func consumeSearchRequest() {
        guard appState.pendingSearchOpen else { return }
        appState.pendingSearchOpen = false
        selected = .search
    }

    private func consumeAccountRequest() {
        guard let accountID = appState.pendingAccountID else { return }
        appState.pendingAccountID = nil
        if let account = appState.account(id: accountID) {
            let inbox = ReaderFolders.inboxName(in: appState.mailFolders(for: account))
            withAnimation(.easeInOut(duration: 0.22)) {
                expandedAccounts.insert(accountID)
            }
            appState.refreshFolders(for: account)
            selected = .accountFolder(accountID, inbox)
        }
    }

    private func consumePendingSendsRequest() {
        guard appState.pendingPendingSendsOpen else { return }
        appState.pendingPendingSendsOpen = false
        selected = .pending
    }

    private func expandableAccountRow(_ account: MailAccount) -> some View {
        let status = MailboxStatus(account: account, appState: appState)
        let hasNickname = !account.displayName.isEmpty && account.displayName != account.email
        let isExpanded = expandedAccounts.contains(account.id)
        let folders = ReaderFolders.visible(appState.mailFolders(for: account))
        let displayFolders: [ReaderFolder] = folders.isEmpty
            ? [ReaderFolder(name: "INBOX", title: "Inbox", systemImage: "tray", kind: .inbox, unseen: nil)]
            : folders

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                let willExpand = !isExpanded
                withAnimation(.easeInOut(duration: 0.22)) {
                    if willExpand {
                        expandedAccounts.insert(account.id)
                    } else {
                        expandedAccounts.remove(account.id)
                    }
                }
                if willExpand {
                    appState.refreshFolders(for: account)
                    let inbox = ReaderFolders.inboxName(in: appState.mailFolders(for: account))
                    selected = .accountFolder(account.id, inbox)
                }
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hasNickname ? account.displayName : account.email)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if hasNickname {
                            Text(account.email)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    MailboxStatusIndicator(status: status)
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(status.kindHelp) · \(status.text)")

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    sidebarSubItemRow(
                        title: "Overview",
                        systemImage: "chart.bar.doc.horizontal",
                        isSelected: selected == .accountOverview(account.id),
                        unread: 0,
                        help: "Services, contacts, and activity summary for \(account.email)"
                    ) {
                        selected = .accountOverview(account.id)
                    }

                    sidebarSubItemRow(
                        title: "Settings",
                        systemImage: "gearshape",
                        isSelected: selected == .accountSettings(account.id),
                        unread: 0,
                        help: "Mailbox settings, sync policy, and export for \(account.email)"
                    ) {
                        selected = .accountSettings(account.id)
                    }

                    Divider()
                        .padding(.vertical, 3)
                        .padding(.horizontal, 6)

                    ForEach(displayFolders) { folder in
                        let isSelected = selected == .accountFolder(account.id, folder.name)
                        let unread = showsFolderBadge(folder) ? (folder.unseen ?? 0) : 0
                        sidebarSubItemRow(
                            title: folder.title,
                            systemImage: folder.systemImage,
                            isSelected: isSelected,
                            unread: unread,
                            help: unread > 0 ? "\(folder.title): \(unread.formatted()) unread" : folder.title
                        ) {
                            selected = .accountFolder(account.id, folder.name)
                        }
                    }
                }
                .padding(.top, 3)
                .padding(.bottom, 4)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .listRowSeparator(.hidden)
    }

    private func sidebarSubItemRow(
        title: String,
        systemImage: String,
        isSelected: Bool,
        unread: Int,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.callout)
                    .foregroundStyle(isSelected ? .white : Color.accentColor)
                    .frame(width: 18)
                Text(title)
                    .font(.callout)
                    .foregroundStyle(isSelected ? .white : .primary)
                    .lineLimit(1)
                Spacer()
                if unread > 0 {
                    Text("\(unread)")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(isSelected ? .white.opacity(0.9) : .secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                isSelected ? Color.accentColor : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func showsFolderBadge(_ folder: ReaderFolder) -> Bool {
        folder.kind == .inbox || folder.kind == .other || folder.kind == .spam
    }
}

/// The middle column's title, shown in the toolbar strip above it. It also keeps the toolbar split at that column's
/// edge: SwiftUI only splits there when the column has an item of its own, otherwise the detail buttons drift left.
struct ColumnToolbarTitle: ToolbarContent {
    let title: String

    var body: some ToolbarContent {
        if #available(macOS 26, *) {
            item.sharedBackgroundVisibility(.hidden)
        } else {
            item
        }
    }

    private var item: some ToolbarContent {
        ToolbarItem {
            Text(title.isEmpty ? " " : title)
                .font(.largeTitle.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .truncationMode(.tail)
                .frame(maxWidth: 260, alignment: .leading)
                .padding(.leading, 6)
                .accessibilityAddTraits(.isHeader)
        }
    }
}

/// Large bold column heading, like the sidebar title in macOS system apps.
struct ColumnTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.largeTitle.bold())
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 6)
    }
}

/// Sync/cache state of a mailbox, shared by the sidebar dot and the mailbox card.
struct MailboxStatus {
    enum Kind { case syncing, error, cached, notSynced }

    let kind: Kind
    /// One entry per stat, shown on its own line in the mailbox card.
    let lines: [String]
    let badge: (title: String, prominent: Bool)?

    var text: String { lines.joined(separator: " · ") }

    var badgeHelp: String? {
        switch badge?.title {
        case "HEADERS": return "Headers only: every folder’s headers sync to this Mac. Messages you open are kept complete."
        case "TEXT": return "Everything except attachments: every message’s text syncs to this Mac."
        case "FULL": return "Everything: every message syncs to this Mac, attachments included."
        default: return nil
        }
    }

    var kindHelp: String {
        switch kind {
        case .syncing: return "Syncing now"
        case .error: return "Red: the last connection to the server failed"
        case .cached: return "Green: mirrored on this Mac"
        case .notSynced: return "Orange: not synced yet"
        }
    }

    static func help(forLine line: String) -> String? {
        if line.hasSuffix("message") || line.hasSuffix("messages") {
            return "Messages stored on this Mac, counting a message filed in several folders once"
        }
        if line.hasSuffix("with text") {
            return "Messages whose text is stored too, so they open and search without the server"
        }
        if line.hasSuffix("complete") || line.hasSuffix("opened") {
            return "Messages stored exactly as the server holds them, attachments included"
        }
        return nil
    }

    @MainActor
    init(account: MailAccount, appState: AppState) {
        let stats = appState.cacheStats(for: account)
        switch account.syncScope {
        case .headers: badge = ("HEADERS", false)
        case .noAttachments: badge = ("TEXT", true)
        case .everything: badge = ("FULL", true)
        }
        if appState.isSyncingCache(for: account) {
            kind = .syncing
            lines = [appState.syncProgressMessage(for: account) ?? "Syncing…"]
        } else if let error = account.lastError, !error.isEmpty {
            kind = .error
            lines = [error]
        } else if stats.contentCount > 0 || stats.lastSyncedAt != nil {
            kind = .cached
            var parts = ["\(stats.contentCount.formatted()) message\(stats.contentCount == 1 ? "" : "s")"]
            switch account.syncScope {
            case .headers:
                if stats.fullCount > 0 { parts.append("\(stats.fullCount.formatted()) opened") }
            case .noAttachments:
                parts.append("\(stats.bodyCount.formatted()) with text")
            case .everything:
                parts.append("\(stats.fullCount.formatted()) complete")
            }
            parts.append(ByteCountFormatter.string(fromByteCount: stats.storageBytes, countStyle: .file))
            if let synced = stats.lastSyncedAt {
                parts.append("Synced \(synced.formatted(date: .omitted, time: .shortened))")
            }
            lines = parts
        } else {
            kind = .notSynced
            lines = ["Not synced yet"]
        }
    }

    var color: Color {
        switch kind {
        case .syncing: return .accentColor
        case .error: return .red
        case .cached: return .green
        case .notSynced: return .orange.opacity(0.8)
        }
    }
}

struct MailboxStatusIndicator: View {
    let status: MailboxStatus

    var body: some View {
        Group {
            if status.kind == .syncing {
                ProgressView().controlSize(.mini)
            } else {
                Circle().fill(status.color).frame(width: 8, height: 8)
            }
        }
        .frame(width: 12, height: 12)
    }
}

/// Summary card at the top of a mailbox's folder column.
struct MailboxInfoCard: View {
    @EnvironmentObject private var appState: AppState
    let account: MailAccount

    var body: some View {
        let status = MailboxStatus(account: account, appState: appState)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                MailboxStatusIndicator(status: status)
                    .help(status.kindHelp)
                if let badge = status.badge {
                    Text(badge.title)
                        .font(.system(size: 9, weight: badge.prominent ? .semibold : .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((badge.prominent ? Color.accentColor : Color.secondary).opacity(0.15))
                        .foregroundStyle(badge.prominent ? Color.accentColor : Color.secondary)
                        .clipShape(Capsule())
                        .help(status.badgeHelp ?? "")
                }
                Text(account.provider.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if status.kind == .syncing {
                let fraction = appState.syncFraction(for: account)
                HStack(spacing: 6) {
                    Group {
                        if let fraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView()
                        }
                    }
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .animation(.easeOut(duration: 0.3), value: fraction)
                    if let fraction {
                        Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
            ForEach(status.lines, id: \.self) { line in
                Text(line)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(status.kind == .error ? Color.red : Color.secondary)
                    .lineLimit(status.kind == .error ? 3 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(MailboxStatus.help(forLine: line) ?? "")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
    }
}

enum MailboxSettingsSection: String, CaseIterable, Identifiable {
    case account
    case syncAndCache
    case export

    var id: String { rawValue }

    var title: String {
        switch self {
        case .account: return "Account"
        case .syncAndCache: return "Sync & Cache"
        case .export: return "Export"
        }
    }

    var icon: String {
        switch self {
        case .account: return "person.crop.circle"
        case .syncAndCache: return "arrow.triangle.2.circlepath"
        case .export: return "square.and.arrow.up"
        }
    }
}

/// Panel 2 when a mailbox's `Settings` item is selected in the sidebar, matching global `SettingsItemList`.
struct MailboxSettingsListColumn: View {
    @Binding var section: MailboxSettingsSection

    var body: some View {
        VStack(spacing: 0) {
            List(selection: Binding(get: { section }, set: { if let value = $0 { section = value } })) {
                Section("Mailbox Settings") {
                    ForEach(MailboxSettingsSection.allCases) { item in
                        Label(item.title, systemImage: item.icon)
                            .tag(item)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

struct AccountDetailView: View {
    @EnvironmentObject private var appState: AppState
    let account: MailAccount
    var section: MailboxSettingsSection? = nil
    @State private var busy = false
    @State private var result: String?
    @State private var showEditAccount = false
    @State private var nickname: String
    @State private var nicknameStatus: String?
    @State private var cacheNotice: String?
    @State private var confirmRemove = false
    @State private var showExportSheet = false
    @State private var exportOptions = MailboxExportOptions()

    init(account: MailAccount, section: MailboxSettingsSection? = nil) {
        self.account = account
        self.section = section
        _nickname = State(initialValue:
            account.displayName == account.email ? "" : account.displayName
        )
    }

    var body: some View {
        let stats = appState.cacheStats(for: account)
        let isSyncing = appState.isSyncingCache(for: account)
        let isExporting = appState.isExportingMailbox(account.id)
        let exportSnapshot = appState.exportSnapshot(for: account)
        let exportStatus = appState.exportStatus(for: account)
        let progressText = appState.syncProgressMessage(for: account)
        let effectivePolicy = appState.settings(for: account).cachePolicy.effective(for: account)

        Form {
            if section == nil || section == .account {
                Section("Nickname") {
                    TextField("Nickname (optional)", text: $nickname)
                    HStack {
                        Button("Save nickname") {
                            saveNickname()
                        }
                        if let nicknameStatus {
                            Text(nicknameStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Account") {
                    LabeledContent("Email", value: account.email)
                    LabeledContent("Provider", value: account.provider.title)
                    LabeledContent("Added", value: account.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if let error = account.lastError, !error.isEmpty {
                        LabeledContent("Last error") {
                            Text(error).foregroundStyle(.red)
                        }
                    }
                    if let result {
                        Text(result)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    FlowLayout {
                        Button(busy ? "Testing…" : "Test connection") {
                            Task { await test() }
                        }
                        .disabled(busy)
                        Button("Modify account credentials…") {
                            showEditAccount = true
                        }
                        if account.imap != nil {
                            Button("Copy App Password") {
                                Task { await copyAppPassword() }
                            }
                            .help("Copies this mailbox’s app password after Touch ID or your Mac password")
                        }
                        Menu("Copy to Vault") {
                            ForEach(otherVaults) { vault in
                                Button(vault.name) {
                                    do {
                                        try appState.copyAccount(account.id, toVault: vault.id)
                                        result = "Copied to \(vault.name). The copy syncs on its own; this mailbox stays here."
                                    } catch {
                                        result = error.localizedDescription
                                    }
                                }
                            }
                        }
                        .fixedSize()
                        .disabled(otherVaults.isEmpty)
                        .help(otherVaults.isEmpty ? "Unlock or create another vault to copy this mailbox into" : "Copy this mailbox and its sign-in to another unlocked vault")
                        Button("Remove account…", role: .destructive) {
                            confirmRemove = true
                        }
                    }
                    Text("Remove account deletes this mailbox’s sign-in from the vault and its cached mail from this Mac. Nothing changes on the server.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if section == nil || section == .export {
                MailboxExportSection(
                    snapshot: exportSnapshot,
                    status: exportStatus,
                    onOpenExportSheet: { showExportSheet = true },
                    onCancelExport: { appState.cancelMailboxExport(accountID: account.id) }
                )
            }

            if section == nil || section == .syncAndCache {
                Section("Background Sync") {
                    SyncMailboxRow(account: account, showsIdentity: false)
                    if let cacheNotice {
                        Text(cacheNotice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    FlowLayout {
                        Button("Clear mailbox cache", role: .destructive) {
                            appState.clearMailboxCache(account: account)
                            cacheNotice = "Cleared cached messages and bodies for \(account.email)."
                        }
                        .disabled(isSyncing || isExporting || (stats.envelopeCount == 0 && stats.contentCount == 0 && stats.folderCount == 0))
                        Button("Sync Settings for All Mailboxes…") {
                            appState.openSettings(.sync)
                        }
                        .help("Settings › Sync lists every mailbox’s sync policy and schedule in one place")
                    }
                    Text("Clear mailbox cache deletes only this mailbox’s local copies. Mail stays on the server, and the next sync downloads it again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Local Cache") {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        if isSyncing {
                            ProgressView()
                                .controlSize(.small)
                            Text(progressText ?? "Syncing…")
                        } else if !effectivePolicy.cacheActive {
                            Circle()
                                .fill(Color.gray)
                                .frame(width: 8, height: 8)
                            Text("Not cached · requests go to server")
                                .foregroundStyle(.secondary)
                        } else if let progressText, !progressText.isEmpty {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 8, height: 8)
                            Text(progressText)
                                .foregroundStyle(.secondary)
                        } else if stats.envelopeCount > 0 || stats.lastSyncedAt != nil {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 8, height: 8)
                            TimelineView(.periodic(from: .now, by: 30)) { context in
                                Text(syncedStatusText(stats: stats, now: context.date))
                            }
                        } else {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 8, height: 8)
                            Text("Not synced yet")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if account.syncScope != .headers && stats.contentCount > 0 {
                    let done = min(account.syncScope == .everything ? stats.fullCount : stats.bodyCount, stats.contentCount)
                    let total = max(stats.contentCount, 1)
                    LabeledContent(account.syncScope == .everything ? "Download progress" : "Text download progress") {
                        HStack(spacing: 8) {
                            ProgressView(value: Double(done), total: Double(total))
                                .frame(width: 120)
                            Text("\(done.formatted()) / \(stats.contentCount.formatted()) (\(done * 100 / total)%)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                LabeledContent("Messages", value: stats.contentCount.formatted())
                LabeledContent("With text", value: stats.bodyCount.formatted())
                LabeledContent("Complete (with attachments)", value: stats.fullCount.formatted())
                LabeledContent("Folders", value: stats.folderCount.formatted())
                LabeledContent("Storage on this Mac") {
                    Text("\(Self.bytes(stats.storageBytes)) (\(Self.bytes(stats.emlBytes)) messages, \(Self.bytes(stats.indexBytes)) search index)")
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Attachments") {
                    Text("\(stats.attachmentCount.formatted()) · \(Self.bytes(stats.attachmentBytes)) total, \(Self.bytes(stats.storedAttachmentBytes)) stored here")
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Today’s download usage") {
                    Text("\(ByteCountFormatter.string(fromByteCount: stats.dailyBandwidthBytes, countStyle: .file)) / \(effectivePolicy.dailyBandwidthCapMB) MB daily safety cap")
                        .foregroundStyle(.secondary)
                }
                if let oldest = stats.oldestMessageAt, let newest = stats.newestMessageAt {
                    LabeledContent("Cached date span") {
                        Text("\(oldest.formatted(date: .abbreviated, time: .omitted)) – \(newest.formatted(date: .abbreviated, time: .omitted))")
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Last synced") {
                    if let synced = stats.lastSyncedAt {
                        Text("\(synced.formatted(date: .abbreviated, time: .shortened)) (\(RelativeDateTimeFormatter().localizedString(for: synced, relativeTo: Date())))")
                    } else {
                        Text("Never")
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Last server check") {
                    if let checked = stats.lastCheckedAt {
                        Text(checked.formatted(date: .abbreviated, time: .standard))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Never")
                            .foregroundStyle(.secondary)
                    }
                }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(account.displayName.isEmpty ? account.email : account.displayName)
        .onChange(of: account.id) { _, _ in
            result = nil
            busy = false
            nicknameStatus = nil
            cacheNotice = nil
            nickname = account.displayName == account.email ? "" : account.displayName
        }
        .onChange(of: account.displayName) { _, value in
            nickname = value == account.email ? "" : value
        }
        .confirmationDialog(
            "Remove \(account.email)?",
            isPresented: $confirmRemove,
            titleVisibility: .visible
        ) {
            Button("Remove Account", role: .destructive) {
                try? appState.removeAccount(account.id)
            }
        } message: {
            Text("Its sign-in is deleted from this vault and its cached mail from this Mac. Mail on the server is not touched. You can add the account again later.")
        }
        .sheet(isPresented: $showEditAccount) {
            AddAccountView(editingAccount: account)
                .environmentObject(appState)
                .frame(minWidth: 560, minHeight: 500)
        }
        .sheet(isPresented: $showExportSheet) {
            MailboxExportSheet(
                snapshot: exportSnapshot,
                options: $exportOptions,
                onCancel: { showExportSheet = false },
                onExport: { chosen in
                    guard let destination = MailboxExportDestinationPicker.pick(
                        accountEmail: account.email,
                        packaging: chosen.packaging
                    ) else { return }
                    showExportSheet = false
                    appState.startMailboxExport(
                        account: account,
                        options: chosen,
                        destinationURL: destination,
                        syncFirst: false
                    )
                },
                onSyncAndExport: { chosen in
                    guard let destination = MailboxExportDestinationPicker.pick(
                        accountEmail: account.email,
                        packaging: chosen.packaging
                    ) else { return }
                    showExportSheet = false
                    appState.startMailboxExport(
                        account: account,
                        options: chosen,
                        destinationURL: destination,
                        syncFirst: true
                    )
                }
            )
        }
    }

    private var otherVaults: [UnlockedVaultSummary] {
        appState.unlockedVaults.filter { vault in
            !vault.accounts.contains {
                $0.provider == account.provider && $0.email.caseInsensitiveCompare(account.email) == .orderedSame
            }
        }
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private func syncedStatusText(stats: AccountCacheStats, now: Date) -> String {
        guard let checked = stats.lastCheckedAt ?? stats.lastSyncedAt else { return "Synced" }
        if now.timeIntervalSince(checked) < 60 {
            return "Synced · checked just now"
        }
        return "Synced · checked \(RelativeDateTimeFormatter().localizedString(for: checked, relativeTo: now))"
    }

    private func copyAppPassword() async {
        guard await KeychainWrap.confirmOwner(reason: "copy the app password for \(account.email)"),
              let password = (appState.account(id: account.id) ?? account).imap?.password else {
            result = "App password not copied."
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(password, forType: .string)
        // Tells clipboard managers not to record it.
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let copiedChange = pasteboard.changeCount
        result = "App password copied. It’s cleared from the clipboard in 90 seconds."
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(90))
            if pasteboard.changeCount == copiedChange { pasteboard.clearContents() }
        }
    }

    private func saveNickname() {
        do {
            var updated = account
            updated.displayName = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            try appState.updateAccount(updated)
            nicknameStatus = "Saved"
        } catch {
            nicknameStatus = error.localizedDescription
        }
    }

    private func test() async {
        busy = true
        defer { busy = false }
        do {
            let mail = try appState.provider(for: account)
            let message = try await mail.testConnection()
            result = message
            appState.setAccountError(accountID: account.id, message: nil)
        } catch {
            result = error.localizedDescription
            appState.setAccountError(accountID: account.id, message: error.localizedDescription)
        }
    }
}

enum ContentSelection: Hashable {
    case search
    case orders
    case settings
    case pending
    case accountOverview(UUID)
    case accountSettings(UUID)
    case accountFolder(UUID, String)
    /// One local tag's mail across accounts.
    case tag(String)
}

/// Local tags in the sidebar, above the mailboxes: tags belong to this Mac, not to one account.
struct SidebarTagSection: View {
    let tags: [TagSummary]
    @Binding var renaming: TagSummary?
    @Binding var deleting: TagSummary?

    var body: some View {
        if !tags.isEmpty {
            Section("Tags") {
                ForEach(tags) { tag in
                    Label {
                        Text(tag.name).lineLimit(1)
                    } icon: {
                        Image(systemName: "tag.fill")
                            .foregroundStyle(tag.color?.color ?? .secondary)
                    }
                    .help("Mail tagged \(tag.name) in every account. Tags stay on this Mac.")
                    .tag(ContentSelection.tag(tag.name))
                    .contextMenu {
                        TagManageMenu(tag: tag, rename: { renaming = tag }, delete: { deleting = tag })
                    }
                }
            }
        }
    }
}

/// The folder column for one mailbox, followed by either the reader (message list and message) or the mailbox's settings.
enum MailboxPane: Hashable {
    case overview
    case folder(String)
    /// Mail with one local tag, from every folder.
    case tag(String)
    case settings

    static func resolved(_ pane: MailboxPane?, folders: [MailFolderCount]) -> MailboxPane {
        pane ?? .folder(ReaderFolders.inboxName(in: folders))
    }
}

/// A mailbox's folders, shown in the window's middle column.
struct MailboxFolderList: View {
    @EnvironmentObject private var appState: AppState
    let account: MailAccount
    @Binding var pane: MailboxPane?
    @State private var renaming: TagSummary?
    @State private var deleting: TagSummary?
    @State private var tags: [TagSummary] = []

    var body: some View {
        let current = MailboxPane.resolved(pane, folders: appState.mailFolders(for: account))
        let folders = ReaderFolders.visible(appState.mailFolders(for: account))
        VStack(spacing: 0) {
            MailboxInfoCard(account: account)
                .padding(.top, 6)
            List(selection: Binding(get: { current }, set: { pane = $0 })) {
                Section {
                    Label("Overview", systemImage: "chart.bar.doc.horizontal")
                        .help("See all services and contacts this mailbox interacts with")
                        .tag(MailboxPane.overview)
                    Label("Mailbox Settings", systemImage: "gearshape")
                        .tag(MailboxPane.settings)
                }
                Section("Folders") {
                    if folders.isEmpty {
                        Label("Inbox", systemImage: "tray")
                            .tag(MailboxPane.folder("INBOX"))
                    }
                    ForEach(folders) { folder in
                        Label(folder.title, systemImage: folder.systemImage)
                            .lineLimit(1)
                            .badge(showsBadge(folder) ? (folder.unseen ?? 0) : 0)
                            .help(folderHelp(folder))
                            .tag(MailboxPane.folder(folder.name))
                    }
                }
                if !tags.isEmpty {
                    Section("Tags") {
                        ForEach(tags) { tag in
                            Label {
                                Text(tag.name).lineLimit(1)
                            } icon: {
                                Image(systemName: "tag.fill")
                                    .foregroundStyle(tag.color?.color ?? .secondary)
                            }
                            .help("Mail tagged \(tag.name) in every folder. Tags stay on this Mac.")
                            .tag(MailboxPane.tag(tag.name))
                            .contextMenu {
                                TagManageMenu(
                                    tag: tag,
                                rename: { renaming = tag },
                                    delete: { deleting = tag }
                                )
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .modifier(TagManagement(
            renaming: $renaming,
            deleting: $deleting,
            renamed: { old, new in
                if case .tag(let shown) = pane, TagName.key(shown) == TagName.key(old) { pane = .tag(new) }
            },
            deleted: { name in
                if case .tag(let shown) = pane, TagName.key(shown) == TagName.key(name) { pane = nil }
            }
        ))
        .onAppear { appState.refreshFolders(for: account) }
        .onChange(of: account.id) { _, _ in appState.refreshFolders(for: account) }
        .task(id: "\(account.id)|\(appState.cacheRevision)") {
            let accountID = account.id
            let loaded = await Task.detached(priority: .utility) {
                MailboxCacheStore.$currentReadLane.withValue(.background) {
                    MailboxCacheStore.shared.tagList(accountID: accountID).filter { $0.messages + $0.conversations > 0 }
                }
            }.value
            if !Task.isCancelled && loaded != tags {
                tags = loaded
            }
        }
    }

    private func folderHelp(_ folder: ReaderFolder) -> String {
        guard showsBadge(folder), let unseen = folder.unseen, unseen > 0 else { return folder.title }
        return "\(folder.title): \(unseen.formatted()) unread"
    }

    private func showsBadge(_ folder: ReaderFolder) -> Bool {
        folder.kind == .inbox || folder.kind == .other || folder.kind == .spam
    }
}

/// The open folder (message list and reader) or the mailbox's settings, shown in the window's detail column.
struct MailboxPaneDetail: View {
    @EnvironmentObject private var appState: AppState
    let account: MailAccount
    let pane: MailboxPane?

    var body: some View {
        switch MailboxPane.resolved(pane, folders: appState.mailFolders(for: account)) {
        case .overview:
            AccountOverviewView(account: account)
                .id("\(account.id)|overview")
        case .settings:
            AccountDetailView(account: account)
        case .folder(let name):
            MailboxReaderView(account: account, folder: name)
                .id("\(account.id)|\(name)")
        case .tag(let name):
            MailboxReaderView(account: account, folder: "", tag: name)
                .id("\(account.id)|tag|\(TagName.key(name))")
        }
    }
}
