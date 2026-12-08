import AppKit
import SwiftUI

// MARK: - Orders ViewModel

enum OrdersFilterTab: String, CaseIterable, Identifiable {
    case accounts = "Accounts"
    case merchants = "Merchants"
    var id: String { rawValue }
}

struct MerchantFilterOption: Identifiable, Hashable {
    let key: String
    let displayName: String
    let count: Int
    var id: String { key }
}

@MainActor
final class OrdersModel: ObservableObject {
    @Published private(set) var orders: [OrderRecord] = []
    @Published private(set) var accountFreshness: [OrderAccountFreshness] = []
    @Published private(set) var feedbackState: OrderFeedbackState = .empty
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var hasLoadedOnce: Bool = false
    @Published private(set) var lastError: String?

    @Published var searchText: String = ""
    @Published var filterTab: OrdersFilterTab = .accounts
    @Published var statusFilter: OrdersStatusFilter = .all
    @Published var timeRange: OrdersTimeRange = .days30
    @Published var selectedAccountID: UUID? = nil
    @Published var selectedCarrier: String? = nil
    @Published var selectedMerchants: Set<String> = []
    @Published var includeSpam: Bool = true
    @Published var dismissUnsyncedBanner: Bool = false

    @Published var mergeCandidateOrder: OrderRecord? = nil
    @Published var showingIgnoredSheet: Bool = false

    @Published var selectedOrderID: String?
    @Published var selectedEventID: String?
    @Published private(set) var selectedMessage: MailMessage?
    @Published private(set) var isLoadingMessage: Bool = false
    @Published var toastMessage: String?

    private weak var appState: AppState?
    private let overrideStore: OrderOverrideStore
    private let feedbackStore: OrderFeedbackStore
    private let listCacheStore: OrderListCacheStore
    private var scanTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var pendingRescan = false
    private var messageTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var lastLoadedRevision: Int = -1
    private var lastLoadedAIRevision: Int = -1
    private var lastLoadedFeedbackRevision: Int = -1
    private var lastScanCompletedAt: Date?
    private var hasScannedThisSession = false

    init(
        overrideStore: OrderOverrideStore = OrderOverrideStore(),
        feedbackStore: OrderFeedbackStore = OrderFeedbackStore(),
        listCacheStore: OrderListCacheStore = OrderListCacheStore()
    ) {
        self.overrideStore = overrideStore
        self.feedbackStore = feedbackStore
        self.listCacheStore = listCacheStore
        self.feedbackState = feedbackStore.load()
        if let cached = listCacheStore.load(timeRange: timeRange, includeSpam: includeSpam) {
            self.orders = cached.orders
            self.hasLoadedOnce = true
        }
    }

    var activeCount: Int {
        orders.filter { $0.status.isActive && !$0.isManuallyMarkedDone }.count
    }

    var ignoredTotalCount: Int {
        feedbackState.activeDismissedEmails.count + feedbackState.activeIgnoredSenders.count
    }

    var unsyncedAccounts: [OrderAccountFreshness] {
        accountFreshness.filter { $0.status == "not_synced" || !$0.complete }
    }

    var availableCarriers: [String] {
        Array(Set(orders.flatMap(\.carriers))).sorted()
    }

    var availableMerchants: [MerchantFilterOption] {
        let base = ordersMatchingNonMerchantFilters().filter { matchesStatus($0, filter: statusFilter) }
        var countsByKey: [String: Int] = [:]
        var namesByKey: [String: String] = [:]
        for order in orders {
            let key = order.merchantKey
            if namesByKey[key] == nil || order.merchant.count < (namesByKey[key]?.count ?? Int.max) {
                namesByKey[key] = order.merchant
            }
            if countsByKey[key] == nil { countsByKey[key] = 0 }
        }
        for order in base {
            countsByKey[order.merchantKey, default: 0] += 1
        }
        return countsByKey
            .compactMap { key, count -> MerchantFilterOption? in
                guard count > 0 || selectedMerchants.contains(key) else { return nil }
                let name = namesByKey[key] ?? key
                return MerchantFilterOption(key: key, displayName: name, count: count)
            }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    var hasActiveFilters: Bool {
        statusFilter != .all
            || !selectedMerchants.isEmpty
            || selectedAccountID != nil
            || selectedCarrier != nil
            || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || timeRange != .days30
            || !includeSpam
    }

    func resetFilters() {
        let scopeChanged = timeRange != .days30 || !includeSpam
        statusFilter = .all
        selectedMerchants.removeAll()
        selectedAccountID = nil
        selectedCarrier = nil
        searchText = ""
        timeRange = .days30
        includeSpam = true
        if scopeChanged {
            scopeDidChange()
        }
    }

    func orderCount(forAccountID accountID: UUID) -> Int {
        orders.filter { $0.accountID == accountID }.count
    }

    func toggleMerchant(_ key: String) {
        if selectedMerchants.contains(key) {
            selectedMerchants.remove(key)
        } else {
            selectedMerchants.insert(key)
        }
    }

    func clearMerchantFilter() {
        selectedMerchants.removeAll()
    }

    func count(for filter: OrdersStatusFilter) -> Int {
        ordersMatchingBaseFilters().filter { matchesStatus($0, filter: filter) }.count
    }

    var filteredOrders: [OrderRecord] {
        ordersMatchingBaseFilters().filter { matchesStatus($0, filter: statusFilter) }
    }

    var selectedOrder: OrderRecord? {
        if let id = selectedOrderID, let found = filteredOrders.first(where: { $0.id == id }) {
            return found
        }
        return filteredOrders.first
    }

    var selectedEvent: OrderEmailEvent? {
        guard let order = selectedOrder else { return nil }
        if let eid = selectedEventID, let found = order.emails.first(where: { $0.id == eid }) {
            return found
        }
        return order.emails.first
    }

    func start(appState: AppState) {
        self.appState = appState
        self.feedbackState = feedbackStore.load()
        // Immediately select first cached order if nothing selected yet
        if selectedOrderID == nil, let first = filteredOrders.first {
            selectOrder(first)
        }
        let feedbackChanged = lastLoadedFeedbackRevision != appState.orderFeedbackRevision
        let revisionChanged = lastLoadedRevision != appState.cacheRevision || lastLoadedAIRevision != appState.orderIntelligenceRevision
        let recentlyScanned = lastScanCompletedAt.map { Date().timeIntervalSince($0) < 15 } ?? false
        if !hasScannedThisSession || feedbackChanged || (revisionChanged && !recentlyScanned) {
            refresh(forceCancel: feedbackChanged)
        }
        appState.runOrderIntelligenceOnOrdersOpenIfNeeded()
    }

    func feedbackDidChange() {
        feedbackState = feedbackStore.load()
        refresh(preserveSelection: true, forceCancel: true)
    }

    func scopeDidChange() {
        // Instantly swap in cached snapshot for the newly selected timeRange/includeSpam while refreshing in background
        if let cached = listCacheStore.load(timeRange: timeRange, includeSpam: includeSpam) {
            orders = cached.orders
            hasLoadedOnce = true
            if let first = filteredOrders.first {
                selectOrder(first)
            }
        }
        refresh(preserveSelection: true, forceCancel: true)
    }

    /// Coalesces rapid `cacheRevision` bursts during multi-mailbox sync instead of cancelling in-flight scans.
    func cacheDidChange() {
        guard let appState else { return }
        guard lastLoadedRevision != appState.cacheRevision || lastLoadedAIRevision != appState.orderIntelligenceRevision else { return }
        if isScanning {
            pendingRescan = true
            return
        }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.refresh(preserveSelection: true, forceCancel: false)
        }
    }

    func refresh(preserveSelection: Bool = true, forceCancel: Bool = true) {
        guard let appState else { return }
        debounceTask?.cancel()
        if isScanning && !forceCancel {
            pendingRescan = true
            return
        }
        scanTask?.cancel()
        pendingRescan = false

        let accounts = appState.unlockedVaults.flatMap(\.accounts)
        let inputs = accounts.map { account in
            (account: account, freshness: MailboxFreshness.memorySnapshot(account, state: appState))
        }
        let range = timeRange
        let spam = includeSpam
        let store = overrideStore
        let fbStore = feedbackStore
        let cacheStore = listCacheStore
        let rev = appState.cacheRevision
        let aiRev = appState.orderIntelligenceRevision
        let fbRev = appState.orderFeedbackRevision

        isScanning = true
        lastError = nil

        scanTask = Task { [weak self] in
            do {
                let (result, latestFeedback): (OrderScanResult, OrderFeedbackState) = try await Task.detached(priority: .userInitiated) {
                    let res = try LocalOrderSearch.scan(
                        accounts: inputs,
                        timeRange: range,
                        includeSpam: spam,
                        source: LocalOrderMailSource(),
                        overrideStore: store,
                        feedbackStore: fbStore
                    )
                    cacheStore.save(orders: res.orders, timeRange: range, includeSpam: spam)
                    return (res, fbStore.load())
                }.value
                guard !Task.isCancelled, let self else { return }
                self.orders = result.orders
                self.accountFreshness = result.accountFreshness
                self.feedbackState = latestFeedback
                self.lastLoadedRevision = rev
                self.lastLoadedAIRevision = aiRev
                self.lastLoadedFeedbackRevision = fbRev
                self.lastScanCompletedAt = Date()
                self.hasScannedThisSession = true
                self.hasLoadedOnce = true
                self.isScanning = false

                if !preserveSelection || self.selectedOrderID == nil || !self.filteredOrders.contains(where: { $0.id == self.selectedOrderID }) {
                    if let first = self.filteredOrders.first {
                        self.selectOrder(first)
                    } else {
                        self.selectedOrderID = nil
                        self.selectedEventID = nil
                        self.selectedMessage = nil
                    }
                } else if let event = self.selectedEvent {
                    self.loadMessage(for: event)
                }

                if self.pendingRescan {
                    self.pendingRescan = false
                    self.cacheDidChange()
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.lastError = error.localizedDescription
                self.isScanning = false
            }
        }
    }

    func selectOrder(_ order: OrderRecord) {
        selectedOrderID = order.id
        selectedEventID = order.emails.first?.id
        if let firstEvent = order.emails.first {
            loadMessage(for: firstEvent)
        } else {
            selectedMessage = nil
        }
    }

    func selectEvent(_ event: OrderEmailEvent) {
        selectedEventID = event.id
        loadMessage(for: event)
    }

    private func loadMessage(for event: OrderEmailEvent) {
        messageTask?.cancel()
        isLoadingMessage = true
        let accountID = event.accountID
        let messageID = event.messageID

        messageTask = Task { [weak self] in
            let loaded: MailMessage? = await Task.detached(priority: .userInitiated) {
                MailboxCacheStore.$currentReadLane.withValue(.background) {
                    MailboxCacheStore.shared.getMessage(accountID: accountID, id: messageID)
                }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.selectedMessage = loaded
            self.isLoadingMessage = false
        }
    }

    func setManualStatus(_ order: OrderRecord, status: OrderLifecycleStatus?) {
        let deviceID = appState?.registry.deviceID ?? "local"
        feedbackStore.setManualStatus(
            orderID: order.id,
            anchorEmailKeys: order.emailKeys,
            status: status,
            deviceID: deviceID
        )
        feedbackState = feedbackStore.load()

        if let status {
            if let idx = orders.firstIndex(where: { $0.id == order.id }) {
                orders[idx].status = status
                orders[idx].manualStatus = status
                orders[idx].isManuallyMarkedDone = (status == .delivered)
                listCacheStore.save(orders: orders, timeRange: timeRange, includeSpam: includeSpam)
            }
            let label = status == .canceled ? "canceled" : status.rawValue.lowercased()
            showToast("Marked \(order.merchant) as \(label)")
            appState?.syncVaultStateNow()
        } else {
            showToast("Reset \(order.merchant) to automatic status")
            appState?.syncVaultStateNow()
            refresh(preserveSelection: true)
        }
    }

    func dismissOrder(_ order: OrderRecord, alsoIgnoreSender: Bool) {
        let deviceID = appState?.registry.deviceID ?? "local"
        let senderHeaders = alsoIgnoreSender ? Array(Set(order.emails.map(\.from))) : []
        feedbackStore.dismissOrder(
            emailKeys: order.emailKeys,
            merchantHint: order.merchant,
            subjectHint: order.itemsSummary,
            alsoIgnoreSenders: senderHeaders,
            deviceID: deviceID
        )
        feedbackState = feedbackStore.load()

        if alsoIgnoreSender {
            let ignoredKeys = feedbackState.activeIgnoredSenderKeys
            orders.removeAll { candidate in
                candidate.id == order.id || candidate.emails.allSatisfy { ev in
                    guard let sk = OrderFeedbackState.canonicalSenderKey(from: ev.from) else { return false }
                    return ignoredKeys.contains(sk)
                }
            }
            showToast("Ignored \(order.merchant) sender (not orders)")
        } else {
            orders.removeAll { $0.id == order.id }
            showToast("Marked \(order.merchant) as not an order")
        }
        listCacheStore.save(orders: orders, timeRange: timeRange, includeSpam: includeSpam)

        if selectedOrderID == order.id || !filteredOrders.contains(where: { $0.id == selectedOrderID }) {
            if let first = filteredOrders.first {
                selectOrder(first)
            } else {
                selectedOrderID = nil
                selectedEventID = nil
                selectedMessage = nil
            }
        }
        appState?.syncVaultStateNow()
    }

    func restoreDismissedEmail(_ record: OrderDismissedEmailRecord) {
        let deviceID = appState?.registry.deviceID ?? "local"
        feedbackStore.restoreDismissedEmail(record.emailKey, deviceID: deviceID)
        feedbackState = feedbackStore.load()
        showToast("Restored \(record.merchantHint ?? "email") to Orders")
        appState?.syncVaultStateNow()
        refresh(preserveSelection: true)
    }

    func unignoreSender(_ record: OrderIgnoredSenderRecord) {
        let deviceID = appState?.registry.deviceID ?? "local"
        feedbackStore.unignoreSender(record.senderKey, deviceID: deviceID)
        feedbackState = feedbackStore.load()
        showToast("Removed \(record.senderKey) from ignored senders")
        appState?.syncVaultStateNow()
        refresh(preserveSelection: true)
    }

    func mergeOrder(_ source: OrderRecord, into target: OrderRecord) {
        guard source.id != target.id,
              let srcKey = source.emails.first?.id,
              let dstKey = target.emails.first?.id else { return }
        let deviceID = appState?.registry.deviceID ?? "local"
        feedbackStore.mergeOrders(sourceEmailKey: srcKey, targetEmailKey: dstKey, deviceID: deviceID)
        feedbackState = feedbackStore.load()
        mergeCandidateOrder = nil
        showToast("Merged \(source.merchant) into \(target.merchant)")
        appState?.syncVaultStateNow()
        refresh(preserveSelection: true)
    }

    func unmergeOrder(_ order: OrderRecord) {
        let deviceID = appState?.registry.deviceID ?? "local"
        feedbackStore.unmergeOrder(emailKeys: order.emailKeys, deviceID: deviceID)
        feedbackState = feedbackStore.load()
        showToast("Unmerged \(order.merchant)")
        appState?.syncVaultStateNow()
        refresh(preserveSelection: true)
    }

    func primarySenderKey(for order: OrderRecord) -> String? {
        order.emails.first.flatMap { OrderFeedbackState.canonicalSenderKey(from: $0.from) }
    }

    func syncUnsyncedAccounts() {
        guard let appState else { return }
        let started = appState.syncAllIdleMailboxes()
        if started > 0 {
            showToast("Syncing \(started) mailbox\(started == 1 ? "" : "es")…")
        } else {
            showToast("All mailboxes are already syncing or up to date")
        }
    }

    func openInMailbox(_ event: OrderEmailEvent) {
        guard let appState else { return }
        appState.messageOpenRequest = MessageOpenRequest(
            accountID: event.accountID,
            folder: event.folder,
            messageID: event.messageID,
            message: selectedMessage,
            error: nil
        )
    }

    func copyToClipboard(_ value: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        showToast("Copied \(label): \(value)")
    }

    func openTrackingURL(_ urlString: String) {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            showToast("Invalid tracking URL")
            return
        }
        NSWorkspace.shared.open(url)
    }

    func showToast(_ text: String) {
        toastMessage = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled, self?.toastMessage == text else { return }
            self?.toastMessage = nil
        }
    }

    private func ordersMatchingNonMerchantFilters() -> [OrderRecord] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return orders.filter { order in
            if let accID = selectedAccountID, order.accountID != accID {
                return false
            }
            if let carrier = selectedCarrier, !order.carriers.contains(carrier) {
                return false
            }
            if !q.isEmpty {
                let hay = [
                    order.merchant,
                    order.orderNumber ?? "",
                    order.itemsSummary,
                    order.accountEmail,
                    order.shipments.map(\.carrier).joined(separator: " "),
                    order.shipments.compactMap(\.trackingNumber).joined(separator: " ")
                ].joined(separator: " ").lowercased()
                if !hay.contains(q) { return false }
            }
            return true
        }
    }

    private func ordersMatchingBaseFilters() -> [OrderRecord] {
        let base = ordersMatchingNonMerchantFilters()
        guard !selectedMerchants.isEmpty else { return base }
        return base.filter { selectedMerchants.contains($0.merchantKey) }
    }

    private func matchesStatus(_ order: OrderRecord, filter: OrdersStatusFilter) -> Bool {
        switch filter {
        case .all:
            return true
        case .active:
            return order.status.isActive && !order.isManuallyMarkedDone
        case .awaitingShipment:
            return order.status == .ordered
        case .inTransit:
            return [.shipped, .outForDelivery, .delayed, .readyForPickup].contains(order.status)
        case .delivered:
            return order.status == .delivered || order.isManuallyMarkedDone
        case .returnsCanceled:
            return order.status == .returned || order.status == .canceled
        }
    }
}

// MARK: - Status UI Extensions

extension OrderLifecycleStatus {
    var badgeColor: Color {
        switch self {
        case .ordered: return .secondary
        case .shipped: return .blue
        case .outForDelivery: return .orange
        case .delayed: return .red
        case .readyForPickup: return .teal
        case .delivered: return .green
        case .returned: return .purple
        case .canceled: return .secondary
        }
    }

    var systemImage: String {
        switch self {
        case .ordered: return "bag.fill"
        case .shipped: return "shippingbox.fill"
        case .outForDelivery: return "box.truck.fill"
        case .delayed: return "exclamationmark.triangle.fill"
        case .readyForPickup: return "storefront.fill"
        case .delivered: return "checkmark.circle.fill"
        case .returned: return "arrow.uturn.backward.circle.fill"
        case .canceled: return "xmark.circle.fill"
        }
    }
}

// MARK: - Middle Column (Tabs: Merchants | Accounts — matches GlobalSearchMiddleColumn styling)

struct OrdersFilterColumn: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: OrdersModel

    var body: some View {
        let accounts = appState.unlockedVaults.flatMap(\.accounts)
        let merchants = model.availableMerchants
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Orders Filter", selection: $model.filterTab) {
                    Text("Accounts")
                        .tag(OrdersFilterTab.accounts)
                    Text(model.selectedMerchants.isEmpty ? "Merchants" : "Merchants (\(model.selectedMerchants.count))")
                        .tag(OrdersFilterTab.merchants)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)

            List {
                switch model.filterTab {
                case .merchants:
                    merchantsSection(merchants)
                case .accounts:
                    accountsSection(accounts)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            Divider()

            Button {
                model.showingIgnoredSheet = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "eye.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Ignored")
                        .font(.callout)
                    Spacer()
                    if model.ignoredTotalCount > 0 {
                        Text("\(model.ignoredTotalCount)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.16)))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Review and restore dismissed orders or ignored senders")
        }
        .background(Color(nsColor: .controlBackgroundColor).ignoresSafeArea(edges: .top))
    }

    @ViewBuilder
    private func merchantsSection(_ merchants: [MerchantFilterOption]) -> some View {
        if merchants.isEmpty {
            Text("No merchants in current view.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .listRowBackground(Color.clear)
        } else {
            Section {
                ForEach(merchants) { merchant in
                    let isSelected = model.selectedMerchants.contains(merchant.key)
                    Button {
                        model.toggleMerchant(merchant.key)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.caption)
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))
                            Text(merchant.displayName)
                                .font(.callout.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.accentColor : .primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            Text("\(merchant.count)")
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
            } header: {
                HStack {
                    Text("Merchants")
                    Spacer()
                    if !model.selectedMerchants.isEmpty {
                        Button("Clear") {
                            model.clearMerchantFilter()
                        }
                        .font(.caption2)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func accountsSection(_ accounts: [MailAccount]) -> some View {
        Section {
            let allSelected = model.selectedAccountID == nil
            Button {
                model.selectedAccountID = nil
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "tray.2")
                        .frame(width: 24)
                        .foregroundStyle(allSelected ? Color.accentColor : .secondary)
                    Text("All Mailboxes")
                        .fontWeight(allSelected ? .semibold : .regular)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(model.orders.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(allSelected ? .white : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(allSelected ? Color.accentColor : Color.secondary.opacity(0.16)))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ForEach(accounts) { account in
                let count = model.orderCount(forAccountID: account.id)
                let isSelected = model.selectedAccountID == account.id
                if count > 0 || isSelected {
                    let label = account.displayName.isEmpty ? account.email : account.displayName
                    Button {
                        model.selectedAccountID = isSelected ? nil : account.id
                    } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(isSelected ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.16))
                                .frame(width: 24, height: 24)
                                .overlay {
                                    Text(String(label.prefix(1)).uppercased())
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(isSelected ? Color.accentColor : .primary)
                                }
                            Text(label)
                                .fontWeight(isSelected ? .semibold : .regular)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text("\(count)")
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
            }
        } header: {
            HStack {
                Text("Accounts")
                Spacer()
                if model.selectedAccountID != nil {
                    Button("Reset") {
                        model.selectedAccountID = nil
                    }
                    .font(.caption2)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Horizontal Quick Filter Bar (Matches GlobalQuickFilterBar)

private struct OrdersQuickFilterBar: View {
    @ObservedObject var model: OrdersModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(OrdersStatusFilter.allCases) { filter in
                    statusPill(filter)
                }

                Divider().frame(height: 14)

                timeRangeControl

                if !model.availableCarriers.isEmpty {
                    carrierControl
                }

                spamTogglePill

                if model.hasActiveFilters {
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

    private func statusPill(_ filter: OrdersStatusFilter) -> some View {
        let isSelected = model.statusFilter == filter
        let count = model.count(for: filter)
        return Button {
            model.statusFilter = filter
        } label: {
            HStack(spacing: 4) {
                Text(filter.rawValue)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                if count > 0 {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit())
                        .opacity(isSelected ? 0.9 : 0.7)
                }
            }
            .foregroundStyle(isSelected ? .white : .primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var timeRangeControl: some View {
        let active = model.timeRange != .days30
        return Menu {
            ForEach(OrdersTimeRange.allCases) { range in
                Button {
                    if model.timeRange != range {
                        model.timeRange = range
                        model.scopeDidChange()
                    }
                } label: {
                    HStack {
                        Text(range.rawValue)
                        if model.timeRange == range {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "calendar").font(.caption2)
                Text(model.timeRange.rawValue).font(.caption.weight(active ? .semibold : .regular))
            }
            .foregroundStyle(active ? .white : .primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(active ? Color.accentColor : Color.secondary.opacity(0.14), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Filter order time range")
    }

    private var carrierControl: some View {
        let active = model.selectedCarrier != nil
        return Menu {
            Button {
                model.selectedCarrier = nil
            } label: {
                HStack {
                    Text("All Carriers")
                    if model.selectedCarrier == nil {
                        Image(systemName: "checkmark")
                    }
                }
            }
            Divider()
            ForEach(model.availableCarriers, id: \.self) { carrier in
                Button {
                    model.selectedCarrier = carrier
                } label: {
                    HStack {
                        Text(carrier)
                        if model.selectedCarrier == carrier {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "box.truck").font(.caption2)
                Text(model.selectedCarrier ?? "Carrier").font(.caption.weight(active ? .semibold : .regular))
            }
            .foregroundStyle(active ? .white : .primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(active ? Color.accentColor : Color.secondary.opacity(0.14), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Filter by shipping carrier")
    }

    private var spamTogglePill: some View {
        let isOn = model.includeSpam
        return Button {
            model.includeSpam.toggle()
            model.scopeDidChange()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.octagon").font(.caption2)
                Text(isOn ? "Spam: Included" : "Spam: Hidden")
                    .font(.caption.weight(isOn ? .semibold : .regular))
            }
            .foregroundStyle(isOn ? .white : .primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(isOn ? Color.orange : Color.secondary.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .help("Include or hide order and delivery emails caught by Spam filters")
    }
}

/// Places a shared search bar cleanly inside the detail column's native macOS titlebar/toolbar area,
/// keeping the bar at the very top of the window and restoring the native full-height column divider.
struct DetailSearchToolbar<Content: View>: ToolbarContent {
    @ViewBuilder let content: () -> Content

    var body: some ToolbarContent {
        if #available(macOS 26, *) {
            ToolbarItem(placement: .automatic) {
                content()
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible)
        } else {
            ToolbarItem(placement: .automatic) {
                content()
            }
        }
    }
}

// MARK: - Detail Workspace (Top Toolbar Search + Quick Filters + Resizable List + Lifecycle & Reader)

struct OrdersDetailView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: OrdersModel
    @AppStorage("reader.listColumnWidth") private var listWidth: Double = 340
    @State private var showFreshnessPopover = false

    private static let listRange: ClosedRange<Double> = 240...600
    private static let detailMinWidth: Double = 300

    var body: some View {
        VStack(spacing: 0) {
            OrdersQuickFilterBar(model: model)
            Divider()

            if let error = model.lastError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
                Divider()
            }

            GeometryReader { geometry in
                let available = Double(geometry.size.width) - Double(ColumnResizeHandle.hitWidth)
                let width = max(Self.listRange.lowerBound, min(listWidth, max(Self.listRange.lowerBound, available - Self.detailMinWidth)))
                HStack(spacing: 0) {
                    ordersListPane
                        .frame(width: width)
                        .frame(maxHeight: .infinity, alignment: .top)
                    ColumnResizeHandle(width: $listWidth, range: Self.listRange)
                    orderDetailPane
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }
        }
        .toolbar {
            DetailSearchToolbar {
                searchInputField
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toastMessage {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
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
        }
        .onChange(of: appState.cacheRevision) { _, _ in
            model.cacheDidChange()
        }
        .onChange(of: appState.orderIntelligenceRevision) { _, _ in
            model.cacheDidChange()
        }
        .onChange(of: appState.orderFeedbackRevision) { _, _ in
            model.feedbackDidChange()
        }
        .onChange(of: model.selectedOrderID) { _, newID in
            if let newID, let order = model.filteredOrders.first(where: { $0.id == newID }) {
                if model.selectedEvent?.id == nil || !order.emails.contains(where: { $0.id == model.selectedEvent?.id }) {
                    model.selectOrder(order)
                }
            }
        }
        .sheet(item: $model.mergeCandidateOrder) { sourceOrder in
            MergeOrderPickerSheet(
                sourceOrder: sourceOrder,
                candidates: model.orders.filter { $0.id != sourceOrder.id },
                onMerge: { target in
                    model.mergeOrder(sourceOrder, into: target)
                }
            )
        }
        .sheet(isPresented: $model.showingIgnoredSheet) {
            IgnoredOrdersSheet(
                dismissed: model.feedbackState.activeDismissedEmails,
                ignoredSenders: model.feedbackState.activeIgnoredSenders,
                onRestoreEmail: { model.restoreDismissedEmail($0) },
                onUnignoreSender: { model.unignoreSender($0) }
            )
        }
    }

    private var searchInputField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.body)
                .foregroundStyle(.secondary)
            TextField("Search orders by merchant, item, order #, tracking #…", text: $model.searchText)
                .textFieldStyle(.plain)
                .font(.title3)
            if !model.searchText.isEmpty {
                Button {
                    model.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search text")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.primary.opacity(0.14), lineWidth: 1))
    }

    // MARK: Orders List (Matches GlobalSearchDetailView.resultsListPane)

    private var ordersListPane: some View {
        let hasUnsynced = !model.unsyncedAccounts.isEmpty
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("\(model.filteredOrders.count) order\(model.filteredOrders.count == 1 ? "" : "s") · \(model.activeCount) active")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !model.selectedMerchants.isEmpty {
                    Text("· \(model.selectedMerchants.count) merchant\(model.selectedMerchants.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                }
                if !model.accountFreshness.isEmpty {
                    Button {
                        showFreshnessPopover.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundStyle(hasUnsynced ? .orange : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Local order coverage & mailbox sync status")
                    .popover(isPresented: $showFreshnessPopover, arrowEdge: .bottom) {
                        ordersFreshnessPopover
                    }
                }
                Spacer()
                if appState.orderIntelligenceRunning {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text(appState.orderIntelligenceStatus.isEmpty ? "Analyzing…" : appState.orderIntelligenceStatus)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else if model.isScanning {
                    ProgressView().controlSize(.mini)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            if model.isScanning && !model.hasLoadedOnce {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Scanning stored mail for orders…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.filteredOrders.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Orders", systemImage: "shippingbox")
                } description: {
                    Text("Try widening the time range, adjusting quick filters, or syncing your mailboxes.")
                } actions: {
                    if model.hasActiveFilters {
                        Button("Clear Search & Filters") { model.resetFilters() }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $model.selectedOrderID) {
                    ForEach(model.filteredOrders) { order in
                        OrderListRowCard(
                            order: order,
                            isSelected: model.selectedOrder?.id == order.id,
                            onTrack: { ship in
                                if let url = ship.trackingURL {
                                    model.openTrackingURL(url)
                                }
                            }
                        )
                        .tag(order.id as String?)
                        .contextMenu {
                            orderFeedbackMenuItems(for: order)
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private var ordersFreshnessPopover: some View {
        let unsynced = model.unsyncedAccounts
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Order Coverage")
                    .font(.headline)
                Spacer()
                if !unsynced.isEmpty {
                    Button("Sync Now") {
                        model.syncUnsyncedAccounts()
                        showFreshnessPopover = false
                    }
                    .controlSize(.small)
                }
            }
            if unsynced.isEmpty {
                Text("All \(model.accountFreshness.count) synced mailboxes are up to date.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(unsynced.count) mailbox\(unsynced.count == 1 ? "" : "es") not fully synced — orders in those accounts may be missing:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(unsynced) { acc in
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                Text(acc.accountEmail)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(acc.syncState)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxHeight: 180)
            }
        }
        .padding(12)
        .frame(width: 300)
    }

    // MARK: Order Lifecycle Detail + Linked Emails

    private var orderDetailPane: some View {
        VStack(spacing: 0) {
            if let order = model.selectedOrder {
                HStack(spacing: 6) {
                    Text(order.accountEmail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let num = order.orderNumber {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                        Button {
                            model.copyToClipboard(num, label: "Order #")
                        } label: {
                            Text("#\(num)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Copy order number")
                    }
                    Spacer()
                    Menu {
                        orderFeedbackMenuItems(for: order)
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
                    .help("Mark delivered/canceled, merge orders, or dismiss as not an order")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color(nsColor: .windowBackgroundColor))

                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        orderHeader(order)
                        lifecycleBar(order)
                        shipmentsSection(order)
                        linkedEmailsSection(order)
                    }
                    .padding(18)
                }
                .background(Color(nsColor: .textBackgroundColor))
            } else {
                ContentUnavailableView(
                    "No Order Selected",
                    systemImage: "shippingbox",
                    description: Text("Select an order to inspect tracking and linked emails.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func orderHeader(_ order: OrderRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top bar: avatar + merchant + status pill
            HStack(alignment: .center, spacing: 12) {
                MerchantAvatar(name: order.merchant, size: 38)

                HStack(spacing: 8) {
                    Text(order.merchant)
                        .font(.title3.bold())
                        .lineLimit(1)
                        .truncationMode(.tail)
                    OrderStatusPill(status: order.status)
                    if order.isAIEnriched {
                        Image(systemName: "sparkles")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("Enriched on-device with Apple Intelligence")
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: 8)
            }

            // Full-width item summary
            Text(order.itemsSummary)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            // Wrapping metadata chips — never crushed into narrow vertical columns
            FlowLayout(spacing: 8) {
                if let num = order.orderNumber {
                    Button {
                        model.copyToClipboard(num, label: "Order #")
                    } label: {
                        Label("#\(num)", systemImage: "doc.on.doc")
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy order number")
                }

                if let total = order.totalAmount {
                    Text(total)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(.secondary)
                }

                Text(order.orderedAt.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.vertical, 3)
                    .foregroundStyle(.secondary)

                if order.manualStatus != nil {
                    Label("Manual Status", systemImage: "hand.raised.fill")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }

                if order.isManuallyMerged {
                    Label("Merged", systemImage: "arrow.triangle.merge")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.indigo.opacity(0.14), in: Capsule())
                        .foregroundStyle(.indigo)
                }

                if order.isManuallyPromoted {
                    Label("Added Manually", systemImage: "plus.circle.fill")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.teal.opacity(0.14), in: Capsule())
                        .foregroundStyle(.teal)
                }

                if order.hasSpamEmail {
                    Label("Found in Spam", systemImage: "exclamationmark.octagon.fill")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .foregroundStyle(.orange)
                }

                Text(order.accountEmail)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.vertical, 3)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private func orderFeedbackMenuItems(for order: OrderRecord) -> some View {
        if order.status != .delivered {
            Button {
                model.setManualStatus(order, status: .delivered)
            } label: {
                Label("Mark as Delivered", systemImage: "checkmark.circle")
            }
        }
        if order.status != .canceled {
            Button {
                model.setManualStatus(order, status: .canceled)
            } label: {
                Label("Mark as Canceled", systemImage: "xmark.circle")
            }
        }
        if order.manualStatus != nil {
            Button {
                model.setManualStatus(order, status: nil)
            } label: {
                Label("Reset Status (Auto)", systemImage: "arrow.uturn.backward")
            }
        }

        Divider()

        Button {
            model.mergeCandidateOrder = order
        } label: {
            Label("Merge with Another Order…", systemImage: "arrow.triangle.merge")
        }
        .disabled(model.orders.count < 2)

        if order.isManuallyMerged {
            Button {
                model.unmergeOrder(order)
            } label: {
                Label("Unmerge Order", systemImage: "arrow.triangle.branch")
            }
        }

        Divider()

        Button(role: .destructive) {
            model.dismissOrder(order, alsoIgnoreSender: false)
        } label: {
            Label("Mark as Not an Order", systemImage: "eye.slash")
        }

        if let senderKey = model.primarySenderKey(for: order) {
            Button(role: .destructive) {
                model.dismissOrder(order, alsoIgnoreSender: true)
            } label: {
                Label("Ignore Sender (\(senderKey))", systemImage: "hand.raised.slash")
            }
        }
    }

    private func lifecycleBar(_ order: OrderRecord) -> some View {
        let steps = ["Ordered", "Shipped", "Out for Delivery", "Delivered"]
        let current = order.status.progressStep

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Order Lifecycle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if order.status == .canceled {
                    Text("Canceled")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if order.status == .returned {
                    Text("Returned / Refunded")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.purple)
                        .lineLimit(1)
                } else if order.status == .delivered {
                    Text("Delivered")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                        .lineLimit(1)
                } else if order.status == .delayed {
                    Text("Delayed in transit")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                } else if let eta = order.primaryShipment?.etaText {
                    Text(eta)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if order.status == .ordered {
                    Text("Awaiting shipment")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            // Two-row stepper: dots + connectors aligned horizontally, labels centered directly below each dot
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.offset) { idx, title in
                    let reached = current >= idx
                    let isCurrent = current == idx
                    let dotColor: Color = {
                        if order.status == .canceled { return .secondary.opacity(0.3) }
                        if isCurrent && order.status == .delayed { return .red }
                        if reached { return order.status == .delivered ? .green : .accentColor }
                        return .secondary.opacity(0.25)
                    }()
                    let leftLineColor: Color = current >= idx && order.status != .canceled
                        ? (order.status == .delivered ? Color.green.opacity(0.55) : Color.accentColor.opacity(0.55))
                        : Color.secondary.opacity(0.2)
                    let rightLineColor: Color = current > idx && order.status != .canceled
                        ? (order.status == .delivered ? Color.green.opacity(0.55) : Color.accentColor.opacity(0.55))
                        : Color.secondary.opacity(0.2)

                    VStack(spacing: 6) {
                        HStack(spacing: 0) {
                            Rectangle()
                                .fill(idx == 0 ? Color.clear : leftLineColor)
                                .frame(height: 2)
                            ZStack {
                                Circle()
                                    .fill(dotColor)
                                    .frame(width: 20, height: 20)
                                if reached && order.status != .canceled {
                                    Image(systemName: (isCurrent && order.status == .delayed) ? "exclamationmark" : "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            Rectangle()
                                .fill(idx == steps.count - 1 ? Color.clear : rightLineColor)
                                .frame(height: 2)
                        }

                        Text(title)
                            .font(.caption.weight(isCurrent ? .semibold : .regular))
                            .foregroundStyle(reached ? .primary : .secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                            .padding(.horizontal, 2)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private func shipmentsSection(_ order: OrderRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(order.shipments.count > 1 ? "Shipments (\(order.shipments.count))" : "Tracking")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if order.shipments.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: order.status == .canceled ? "xmark.circle" : "clock")
                        .foregroundStyle(.secondary)
                    Text(order.status == .canceled
                         ? "No shipments — this order was canceled."
                         : "No tracking link yet. It will appear automatically once a shipping email arrives.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            } else {
                ForEach(order.shipments) { ship in
                    VStack(alignment: .leading, spacing: 8) {
                        FlowLayout(spacing: 6) {
                            Text(ship.carrier)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            if order.shipments.count > 1 {
                                Text(ship.label)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            OrderStatusPill(status: ship.status, compact: true)
                            Text(ship.source.rawValue)
                                .font(.caption2)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.1), in: Capsule())
                                .foregroundStyle(.secondary)
                        }

                        FlowLayout(spacing: 8) {
                            if let num = ship.trackingNumber {
                                Text(num)
                                    .font(.callout.monospaced())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .textSelection(.enabled)
                            } else {
                                Text("Merchant tracking link")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let eta = ship.etaText {
                                Text("· \(eta)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        FlowLayout(spacing: 8) {
                            if let num = ship.trackingNumber {
                                Button {
                                    model.copyToClipboard(num, label: "\(ship.carrier) #")
                                } label: {
                                    Label("Copy #", systemImage: "doc.on.doc")
                                }
                                .controlSize(.small)
                            }

                            if let url = ship.trackingURL {
                                Button {
                                    model.openTrackingURL(url)
                                } label: {
                                    Label("Track Package", systemImage: "arrow.up.right.square")
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .help(url)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
                }
            }
        }
    }

    private func linkedEmailsSection(_ order: OrderRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Linked Emails (\(order.emails.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                ForEach(order.emails) { event in
                    let isSelected = model.selectedEvent?.id == event.id
                    Button {
                        model.selectEvent(event)
                    } label: {
                        HStack(spacing: 10) {
                            Text(event.stage)
                                .font(.caption2.weight(.semibold))
                                .frame(width: 94, alignment: .leading)
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                            Text(event.subject)
                                .font(.callout.weight(isSelected ? .semibold : .regular))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(.primary)

                            Spacer()

                            if event.isFromSpam {
                                Text("Spam")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.orange.opacity(0.16), in: Capsule())
                                    .foregroundStyle(.orange)
                            }

                            Text(event.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isSelected ? Color.accentColor.opacity(0.4) : Color.primary.opacity(0.06), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            if let event = model.selectedEvent {
                OrderEmbeddedEmailPreview(
                    event: event,
                    message: model.selectedMessage,
                    isLoading: model.isLoadingMessage,
                    onOpenInMailbox: { model.openInMailbox(event) }
                )
                .padding(.top, 4)
            }
        }
    }
}

// MARK: - Embedded Email Preview in Orders Detail

private struct OrderEmbeddedEmailPreview: View {
    let event: OrderEmailEvent
    let message: MailMessage?
    let isLoading: Bool
    let onOpenInMailbox: () -> Void
    @State private var htmlHeight: CGFloat = 260

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top) {
                    Text(event.subject)
                        .font(.headline)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Open in Mailbox", action: onOpenInMailbox)
                        .controlSize(.small)
                }
                Text("From: \(event.from)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("\(event.date.formatted(date: .long, time: .shortened)) · \(event.folder)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(14)

            if let message {
                MessageTrackingBanner(message: message)
                Divider()
                MailHTMLView(
                    html: MailBodyDocument.html(for: message, allowRemoteContent: false),
                    allowRemoteContent: false,
                    onContentHeight: { height in
                        htmlHeight = max(160, min(height, 640))
                    }
                )
                .frame(height: htmlHeight)
            } else if isLoading {
                Divider()
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading message…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
            } else {
                Divider()
                Text(event.snippet.isEmpty ? "(Body not stored locally)" : event.snippet)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .padding(14)
            }
        }
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.12), lineWidth: 1))
    }
}

// MARK: - Reusable Lightweight Reader Tracking Banner (used in MailboxReaderView & OrdersView)

struct MessageTrackingBanner: View {
    let message: MailMessage
    @State private var links: [ExtractedTrackingLink] = []
    @State private var copiedNumber: String?

    var body: some View {
        Group {
            if !links.isEmpty {
                VStack(spacing: 0) {
                    Divider()
                    VStack(spacing: 6) {
                        ForEach(links.prefix(3)) { link in
                            HStack(spacing: 8) {
                                Image(systemName: "shippingbox.fill")
                                    .font(.caption)
                                    .foregroundStyle(Color.accentColor)
                                Text(link.carrier ?? "Package Tracking")
                                    .font(.caption.weight(.semibold))
                                if let num = link.trackingNumber {
                                    Text(num)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 6)
                                if let num = link.trackingNumber {
                                    Button(copiedNumber == num ? "Copied" : "Copy") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(num, forType: .string)
                                        copiedNumber = num
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                            if copiedNumber == num { copiedNumber = nil }
                                        }
                                    }
                                    .controlSize(.mini)
                                }
                                if let urlStr = link.url,
                                   let url = URL(string: urlStr),
                                   let scheme = url.scheme?.lowercased(),
                                   scheme == "https" || scheme == "http" {
                                    Button("Track ↗") {
                                        NSWorkspace.shared.open(url)
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.borderedProminent)
                                    .help(urlStr)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.07))
                }
            }
        }
        .task(id: message.id) {
            let body = message.body
            let html = message.bodyHTML
            let extracted = await Task.detached(priority: .userInitiated) {
                OrderTrackingExtractor.extract(bodyText: body, bodyHTML: html)
            }.value
            links = extracted
        }
    }
}

// MARK: - Supporting Row & Badge Views

private struct OrderListRowCard: View {
    let order: OrderRecord
    let isSelected: Bool
    let onTrack: (OrderShipment) -> Void
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                MerchantAvatar(name: order.merchant, size: 22)
                Text(order.merchant)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                OrderStatusPill(status: order.status, compact: true, onSelectedRow: isSelected)
            }

            Text(order.itemsSummary)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(2)

            HStack(spacing: 6) {
                if let ship = order.primaryShipment {
                    Text(ship.carrier)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    if order.shipments.count > 1 {
                        Text("+\(order.shipments.count - 1)")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                    if order.status.isActive, let eta = ship.etaText {
                        Text("· \(eta)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text(order.status == .canceled ? "Canceled" : (order.status == .delivered ? "Delivered" : (order.status == .returned ? "Returned" : "Awaiting shipment")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if order.hasSpamEmail {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .help("Rescued from Spam")
                }

                if let ship = order.primaryShipment, ship.trackingURL != nil, (isHovering || isSelected) {
                    Button {
                        onTrack(ship)
                    } label: {
                        Text("Track ↗")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                } else {
                    Text("\(order.emails.count) mail\(order.emails.count == 1 ? "" : "s")")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

private struct OrderStatusPill: View {
    let status: OrderLifecycleStatus
    var compact: Bool = false
    var onSelectedRow: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: status.systemImage)
                .font(.system(size: compact ? 9 : 10))
            Text(status.rawValue)
                .font(compact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, compact ? 7 : 8)
        .padding(.vertical, compact ? 2 : 3)
        .background {
            if onSelectedRow {
                Capsule().fill(Color(nsColor: .textBackgroundColor).opacity(0.92))
            }
            Capsule().fill(status.badgeColor.opacity(0.16))
        }
        .foregroundStyle(status.badgeColor)
    }
}

private struct MerchantAvatar: View {
    let name: String
    let size: CGFloat

    private var color: Color {
        let palette: [Color] = [.indigo, .blue, .teal, .orange, .purple, .mint, .pink, .cyan]
        let hash = name.lowercased().unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }

    private var initial: String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26)
                .fill(color.opacity(0.15))
                .frame(width: size, height: size)
            Text(initial.isEmpty ? "?" : initial)
                .font(.system(size: size * 0.48, weight: .bold))
                .foregroundStyle(color)
        }
    }
}

// MARK: - Merge Order Picker Sheet

private struct MergeOrderPickerSheet: View {
    let sourceOrder: OrderRecord
    let candidates: [OrderRecord]
    let onMerge: (OrderRecord) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var filteredCandidates: [OrderRecord] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = candidates.filter { order in
            guard !q.isEmpty else { return true }
            let hay = "\(order.merchant) \(order.orderNumber ?? "") \(order.itemsSummary) \(order.accountEmail)".lowercased()
            return hay.contains(q)
        }
        // Surface likely split matches (matching order # or same merchant) at the top
        let srcOrd = sourceOrder.orderNumber?.lowercased()
        let srcMerch = sourceOrder.merchantKey
        return base.sorted { a, b in
            func priority(_ o: OrderRecord) -> Int {
                if let srcOrd, !srcOrd.isEmpty, o.orderNumber?.lowercased() == srcOrd { return 2 }
                if o.merchantKey == srcMerch { return 1 }
                return 0
            }
            let pa = priority(a), pb = priority(b)
            if pa != pb { return pa > pb }
            return a.lastUpdatedAt > b.lastUpdatedAt
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Merge Order Into…")
                        .font(.headline)
                    Text("Combine \"\(sourceOrder.merchant)\" (\(sourceOrder.itemsSummary)) with another order. Target merchant name is kept.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search merchant, order #, item…", text: $searchText)
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.14), lineWidth: 1))

            if filteredCandidates.isEmpty {
                ContentUnavailableView("No Matching Orders", systemImage: "shippingbox")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredCandidates) { target in
                    Button {
                        onMerge(target)
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            MerchantAvatar(name: target.merchant, size: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(target.merchant)
                                        .font(.callout.weight(.semibold))
                                    OrderStatusPill(status: target.status, compact: true)
                                    if let num = target.orderNumber {
                                        Text("#\(num)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(target.itemsSummary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(target.orderedAt.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.inset)
            }
        }
        .padding(16)
        .frame(width: 520, height: 420)
    }
}

// MARK: - Ignored Orders & Senders Manager Sheet

private struct IgnoredOrdersSheet: View {
    let dismissed: [OrderDismissedEmailRecord]
    let ignoredSenders: [OrderIgnoredSenderRecord]
    let onRestoreEmail: (OrderDismissedEmailRecord) -> Void
    let onUnignoreSender: (OrderIgnoredSenderRecord) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ignored Orders & Senders")
                        .font(.headline)
                    Text("Items marked as not an order stay hidden across rescans and sync via iCloud.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            if dismissed.isEmpty && ignoredSenders.isEmpty {
                ContentUnavailableView(
                    "Nothing Ignored",
                    systemImage: "checkmark.circle",
                    description: Text("Orders or senders you mark as not an order will appear here so you can restore them anytime.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !ignoredSenders.isEmpty {
                        Section("Ignored Senders (\(ignoredSenders.count))") {
                            ForEach(ignoredSenders, id: \.senderKey) { rec in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(rec.senderKey)
                                            .font(.callout.monospaced())
                                            .lineLimit(1)
                                        if rec.displaySender != rec.senderKey {
                                            Text(rec.displaySender)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Button("Remove") {
                                        onUnignoreSender(rec)
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                    }

                    if !dismissed.isEmpty {
                        Section("Dismissed Order Emails (\(dismissed.count))") {
                            ForEach(dismissed, id: \.emailKey) { rec in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(rec.merchantHint ?? "Dismissed email")
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1)
                                        if let subj = rec.subjectHint, !subj.isEmpty {
                                            Text(subj)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Button("Restore") {
                                        onRestoreEmail(rec)
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .padding(16)
        .frame(width: 520, height: 420)
    }
}

// MARK: - Reusable "Mark as Order" Controls (for MailboxReaderView)

struct MarkAsOrderMenuItems: View {
    let accountID: UUID
    let messageID: String
    var onMarked: (() -> Void)? = nil
    @EnvironmentObject private var appState: AppState

    var body: some View {
        let recent = appState.recentCachedOrdersForPromotion(limit: 12)
        if recent.isEmpty {
            Button {
                appState.markEmailAsOrder(accountID: accountID, messageID: messageID)
                onMarked?()
            } label: {
                Label("Mark as Order", systemImage: "shippingbox")
            }
        } else {
            Menu {
                Button {
                    appState.markEmailAsOrder(accountID: accountID, messageID: messageID)
                    onMarked?()
                } label: {
                    Label("Create New Order", systemImage: "plus.circle")
                }
                Divider()
                ForEach(recent) { order in
                    let preview = String(order.itemsSummary.prefix(38))
                    Button {
                        appState.markEmailAsOrder(accountID: accountID, messageID: messageID, targetOrder: order)
                        onMarked?()
                    } label: {
                        Text("Add to \(order.merchant): \(preview)")
                    }
                }
            } label: {
                Label("Mark as Order", systemImage: "shippingbox")
            }
        }
    }
}

struct MarkAsOrderHeaderMenu: View {
    let accountID: UUID
    let messageID: String
    @EnvironmentObject private var appState: AppState
    @State private var marked = false

    var body: some View {
        let recent = appState.recentCachedOrdersForPromotion(limit: 12)
        Menu {
            Button {
                trigger(target: nil)
            } label: {
                Label("Mark as New Order", systemImage: "plus.circle")
            }
            if !recent.isEmpty {
                Divider()
                Menu("Add to Existing Order") {
                    ForEach(recent) { order in
                        let preview = String(order.itemsSummary.prefix(38))
                        Button("\(order.merchant) — \(preview)") {
                            trigger(target: order)
                        }
                    }
                }
            }
        } label: {
            Label(marked ? "Marked as Order" : "Mark as Order", systemImage: marked ? "checkmark" : "shippingbox")
                .labelStyle(.iconOnly)
                .frame(width: 16, height: 16)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Mark this email as an order in Orders & Packages")
        .accessibilityLabel(marked ? "Marked as order" : "Mark email as order")
    }

    private func trigger(target: OrderRecord?) {
        appState.markEmailAsOrder(accountID: accountID, messageID: messageID, targetOrder: target)
        marked = true
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            marked = false
        }
    }
}
