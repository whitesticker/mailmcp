import Combine
import SwiftUI

/// Which mail a sidebar tag shows: every account at once, or one account's.
enum TagScope: Hashable {
    case all
    case account(UUID)
}

/// The middle column for a sidebar tag: all accounts, then each account with mail carrying the tag.
struct TagAccountList: View {
    @EnvironmentObject private var appState: AppState
    let tag: String
    @Binding var scope: TagScope?

    var body: some View {
        let _ = appState.cacheRevision
        let tagged = MailboxCacheStore.shared.accountsWithTag(tag)
        let accounts = appState.unlockedVaults.flatMap(\.accounts).filter { tagged.contains($0.id) }
        List(selection: Binding(get: { scope ?? .all }, set: { scope = $0 })) {
            Section {
                Label("All Accounts", systemImage: "tray.2")
                    .help("Mail tagged \(tag) in every account and folder. Tags stay on this Mac.")
                    .tag(TagScope.all)
            }
            if !accounts.isEmpty {
                Section("Accounts") {
                    ForEach(accounts) { account in
                        Label(TaggedMailModel.label(for: account), systemImage: "person.crop.circle")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(account.email)
                            .tag(TagScope.account(account.id))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

/// One tag's mail across accounts: a reader model per account that has the tag, merged into one list newest first.
/// Message ids repeat across accounts (IMAP ids are folder and UID), so list tags carry the account.
@MainActor
final class TaggedMailModel: ObservableObject {
    struct Entry: Identifiable {
        let reader: MailboxReaderModel
        let row: ConversationRow
        var id: String { TaggedMailModel.listTag(reader.accountID, row.id) }
    }

    let tag: String
    @Published private(set) var readers: [MailboxReaderModel] = []
    @Published var filterQuery: String = ""
    @Published var selectedAccountID: UUID? = nil
    @Published var unreadOnly: Bool = false
    @Published var starredOnly: Bool = false
    /// Stands in for the toolbar and reading pane while nothing is selected.
    let idle: MailboxReaderModel
    private weak var appState: AppState?
    private var observers: [AnyCancellable] = []

    private nonisolated static let childMark = "child|"

    init(tag: String) {
        self.tag = tag
        idle = MailboxReaderModel(accountID: UUID(), folder: "", tag: tag)
    }

    static func label(for account: MailAccount) -> String {
        account.displayName.isEmpty ? account.email : account.displayName
    }

    nonisolated static func listTag(_ accountID: UUID, _ id: String, child: Bool = false) -> String {
        accountID.uuidString + "|" + (child ? childMark : "") + id
    }

    func start(appState: AppState) {
        guard self.appState == nil else { return }
        self.appState = appState
        addTaggedAccounts()
    }

    func stop() {
        for reader in readers { reader.stop() }
    }

    /// Accounts that gain the tag join the list; ones that lose it keep an empty reader until the view closes.
    func addTaggedAccounts() {
        guard let appState else { return }
        let tagged = MailboxCacheStore.shared.accountsWithTag(tag)
        for account in appState.unlockedVaults.flatMap(\.accounts)
        where tagged.contains(account.id) && !readers.contains(where: { $0.accountID == account.id }) {
            let reader = MailboxReaderModel(accountID: account.id, folder: "", tag: tag)
            observers.append(reader.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() })
            readers.append(reader)
            reader.start(appState: appState)
        }
    }

    func cacheDidChange() {
        addTaggedAccounts()
        for reader in readers { reader.cacheDidChange() }
    }

    func recentPromotionOrders(limit: Int = 12) -> [OrderRecord] {
        appState?.recentCachedOrdersForPromotion(limit: limit) ?? []
    }

    var hasActiveFilters: Bool {
        selectedAccountID != nil || unreadOnly || starredOnly || !filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func resetFilters() {
        selectedAccountID = nil
        unreadOnly = false
        starredOnly = false
        filterQuery = ""
    }

    var entries: [Entry] {
        let q = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return readers
            .filter { selectedAccountID == nil || $0.accountID == selectedAccountID }
            .flatMap { reader in reader.rows.map { Entry(reader: reader, row: $0) } }
            .filter { entry in
                if unreadOnly && !entry.row.isUnread { return false }
                if starredOnly && !entry.row.isStarred { return false }
                if !q.isEmpty {
                    let m = entry.row.latest
                    let hay = "\(m.from) \(m.to.joined(separator: " ")) \(m.subject) \(m.snippet)".lowercased()
                    if !hay.contains(q) { return false }
                }
                return true
            }
            .sorted { ($0.row.latest.date ?? .distantPast) > ($1.row.latest.date ?? .distantPast) }
    }

    var selected: MailboxReaderModel? { readers.first { $0.selectedID != nil } }
    /// The reader whose alert is up, else the selected one.
    var alerting: MailboxReaderModel {
        readers.first { $0.actionError != nil || $0.newTagRequest != nil } ?? selected ?? idle
    }

    var reachedEnd: Bool { readers.allSatisfy(\.reachedEnd) }
    var hasLoadedOnce: Bool { readers.allSatisfy(\.hasLoadedOnce) }

    func loadMore() {
        for reader in readers where !reader.reachedEnd { reader.loadMore() }
    }

    func reader(for account: UUID) -> MailboxReaderModel? {
        readers.first { $0.accountID == account }
    }

    var selection: String? {
        guard let reader = selected, let id = reader.selectedID, let row = reader.selectedRow else { return nil }
        let single = !reader.showsConversation && reader.expandedKeys.contains(row.key)
        return Self.listTag(reader.accountID, single ? id : row.id, child: single)
    }

    func select(_ value: String?) {
        guard let value, let bar = value.firstIndex(of: "|"),
              let account = UUID(uuidString: String(value[..<bar])), let reader = reader(for: account) else {
            for reader in readers { reader.select(nil) }
            return
        }
        for other in readers where other !== reader { other.select(nil) }
        let rest = String(value[value.index(after: bar)...])
        if rest.hasPrefix(Self.childMark) {
            reader.selectSingle(String(rest.dropFirst(Self.childMark.count)))
        } else {
            reader.selectRow(rest)
        }
    }
}

/// Hosts the active `TaggedMailModel` shared between Panel 2 (list) and Panel 3 (reading pane).
@MainActor
final class ActiveTagCoordinator: ObservableObject {
    @Published private(set) var model: TaggedMailModel?
    private var activeTag: String?

    func activate(tag: String, appState: AppState) {
        if let activeTag, TagName.key(activeTag) == TagName.key(tag), model != nil {
            return
        }
        model?.stop()
        activeTag = tag
        let fresh = TaggedMailModel(tag: tag)
        model = fresh
        fresh.start(appState: appState)
    }

    func deactivate() {
        model?.stop()
        model = nil
        activeTag = nil
    }

    func cacheDidChange() {
        model?.cacheDidChange()
    }
}

/// Panel 2 for a global tag: centered filter bar, account dropdown, quick pills, count bar, and tagged list.
struct TaggedMailListColumn: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: TaggedMailModel

    var body: some View {
        let taggedAccountIDs = Set(model.readers.map(\.accountID))
        let accounts = appState.unlockedVaults.flatMap(\.accounts).filter { taggedAccountIDs.contains($0.id) }
        let entries = model.entries
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                UnifiedPanelSearchBar(
                    text: $model.filterQuery,
                    placeholder: "Filter #\(model.tag)…"
                )

                // Row 1: Account filter dropdown (no pill)
                FlowLayout(spacing: 10) {
                    Menu {
                        Button {
                            model.selectedAccountID = nil
                        } label: {
                            HStack {
                                Text("All Accounts")
                                if model.selectedAccountID == nil { Image(systemName: "checkmark") }
                            }
                        }
                        if !accounts.isEmpty {
                            Divider()
                            ForEach(accounts) { account in
                                Button {
                                    model.selectedAccountID = account.id
                                } label: {
                                    HStack {
                                        Text(TaggedMailModel.label(for: account))
                                        if model.selectedAccountID == account.id { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        }
                    } label: {
                        let label = model.selectedAccountID
                            .flatMap { id in accounts.first(where: { $0.id == id }) }
                            .map(TaggedMailModel.label(for:)) ?? "All Accounts"
                        PanelDropdownLabel(
                            title: label,
                            icon: "tray.2",
                            active: model.selectedAccountID != nil
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                // Row 2: Uniform capsule pills
                FlowLayout(spacing: 6) {
                    PanelFilterToggleChip(title: "Unread", icon: "circle.inset.filled", isOn: $model.unreadOnly)
                    PanelFilterToggleChip(title: "Starred", icon: "star.fill", isOn: $model.starredOnly)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))

            Divider()

            HStack {
                Text("\(entries.count) \(entries.count == 1 ? "conversation" : "conversations")")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if model.hasActiveFilters {
                    Button("Reset") { model.resetFilters() }
                        .font(.caption2)
                        .buttonStyle(.link)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            TaggedMessageList(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// Panel 3 for a global tag: reading pane + unified 6-action per-mail toolbar.
struct TaggedMailDetailColumn: View {
    @ObservedObject var model: TaggedMailModel

    var body: some View {
        MessageReadingPane(model: model.selected ?? model.idle)
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .toolbar { ReaderToolbar(model: model.selected ?? model.idle) }
            .modifier(ReaderAlerts(model: model.alerting))
    }
}

/// Every account's mail with one tag, laid out like the folder reader.
struct TaggedMailView: View {
    @EnvironmentObject private var appState: AppState
    let tag: String
    @StateObject private var model: TaggedMailModel
    @AppStorage("reader.listColumnWidth") private var listWidth: Double = 340

    private static let listRange: ClosedRange<Double> = 240...600
    private static let readerMinWidth: Double = 300

    init(tag: String) {
        self.tag = tag
        _model = StateObject(wrappedValue: TaggedMailModel(tag: tag))
    }

    var body: some View {
        GeometryReader { geometry in
            let available = Double(geometry.size.width) - Double(ColumnResizeHandle.hitWidth)
            let width = max(Self.listRange.lowerBound, min(listWidth, available - Self.readerMinWidth))
            HStack(spacing: 0) {
                TaggedMessageList(model: model)
                    .frame(width: width)
                ColumnResizeHandle(width: $listWidth, range: Self.listRange)
                MessageReadingPane(model: model.selected ?? model.idle)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
        }
        .navigationTitle(tag)
        .onChange(of: appState.cacheRevision) { _, _ in model.cacheDidChange() }
        .onAppear { model.start(appState: appState) }
        .onDisappear { model.stop() }
        .toolbar { ReaderToolbar(model: model.selected ?? model.idle) }
        .modifier(ReaderAlerts(model: model.alerting))
    }
}

private struct TaggedMessageList: View {
    @ObservedObject var model: TaggedMailModel

    var body: some View {
        let entries = model.entries
        if entries.isEmpty {
            emptyState
        } else {
            let showsAccount = model.readers.count > 1
            let destinations = Dictionary(uniqueKeysWithValues: model.readers.map { ($0.accountID, $0.moveDestinations()) })
            let recentOrders = model.recentPromotionOrders(limit: 12)
            List(selection: Binding(get: { model.selection }, set: { model.select($0) })) {
                ForEach(entries) { entry in
                    let reader = entry.reader
                    let expanded = reader.expandedKeys.contains(entry.row.key)
                    MessageRow(
                        row: entry.row,
                        showsRecipients: false,
                        isExpanded: expanded,
                        tagColor: reader.tagColor,
                        accountLabel: showsAccount ? reader.account.map(TaggedMailModel.label(for:)) : nil,
                        onToggleStar: { reader.toggleStar(id: entry.row.latest.id) },
                        toggle: { reader.toggleExpanded(entry.row) }
                    )
                    .tag(entry.id as String?)
                    .contextMenu {
                        ReaderRowMenu(
                            model: reader, message: entry.row.latest, row: entry.row,
                            destinations: destinations[reader.accountID] ?? [], recentOrders: recentOrders, conversation: true
                        )
                    }
                    if expanded {
                        ForEach(reader.children(of: entry.row)) { child in
                            ConversationChildRow(
                                message: child,
                                folder: "",
                                ownAddress: reader.account?.email,
                                onToggleStar: { reader.toggleStar(id: child.id) }
                            )
                                .tag(TaggedMailModel.listTag(reader.accountID, child.id, child: true) as String?)
                                .contextMenu {
                                    ReaderRowMenu(
                                        model: reader, message: child, row: entry.row,
                                        destinations: destinations[reader.accountID] ?? [], recentOrders: recentOrders, conversation: false
                                    )
                                }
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
                if let reader = model.selected, reader.canTrash { reader.remove(id: reader.selectedID, .trash) }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !model.hasLoadedOnce {
            ProgressView("Loading messages…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("No Messages", systemImage: "tag", description: Text("No stored mail has the tag \(model.tag)."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
