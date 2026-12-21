import AppKit
import CryptoKit
import Foundation
import IOKit.ps
import SwiftUI

/// Manages hiding the Dock icon (`.accessory`) when the main window is closed and restoring `.regular`
/// whenever a main window is open so macOS app switching (`⌘Tab`) and menu bar shortcuts work normally.
@MainActor
enum DockVisibilityController {
    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    static func isMainAppWindow(_ window: NSWindow) -> Bool {
        window.canBecomeMain && window.identifier?.rawValue != "recent-calls"
    }

    static func hasVisibleMainWindow(excluding closing: NSWindow? = nil) -> Bool {
        guard let app = NSApp else { return false }
        return app.windows.contains { window in
            window !== closing && isMainAppWindow(window) && window.isVisible
        }
    }

    static func prepareForMainWindow() {
        guard !isRunningTests, let app = NSApp else { return }
        if app.activationPolicy() != .regular {
            app.setActivationPolicy(.regular)
        }
    }

    static func sync(hideWhenClosed: Bool, excluding closing: NSWindow? = nil) {
        guard !isRunningTests, let app = NSApp else { return }
        let target: NSApplication.ActivationPolicy = (hideWhenClosed && !hasVisibleMainWindow(excluding: closing))
            ? .accessory
            : .regular
        if app.activationPolicy() != target {
            app.setActivationPolicy(target)
        }
    }
}

enum PowerState {
    static func deferReason() -> String? {
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return "Low Power Mode is on"
        }
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?,
           source == kIOPMBatteryPowerKey {
            return "running on battery"
        }
        return nil
    }
}

struct VaultMergeSession: Identifiable {
    var id = UUID()
    var vaultID: UUID
    var incomingURL: URL?
    var incomingPayload: VaultPayload
    var preview: VaultMergePreview
    var isReplicaConflict: Bool
    var accountChoices: [String: MergeChoice]
    var settingsChoice: MergeChoice
}

struct UnlockedVaultSummary: Identifiable {
    var id: UUID
    var name: String
    var accounts: [MailAccount]
}

/// A resolved message link: the window selects `folder` of the account, then the reader shows `message` or `error`.
struct MessageOpenRequest: Identifiable, Equatable {
    let id = UUID()
    let accountID: UUID
    let folder: String
    let messageID: String
    let message: MailMessage?
    let error: String?
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case safety
    case sync
    case intelligence
    case cache
    case oauth
    case vault
    case mcp

    var id: String { rawValue }

    var title: String {
        switch self {
        case .safety: return "Safety"
        case .sync: return "Sync"
        case .intelligence: return "Order Intelligence"
        case .cache: return "Storage"
        case .oauth: return "OAuth"
        case .vault: return "Vault"
        case .mcp: return "MCP"
        }
    }

    var icon: String {
        switch self {
        case .safety: return "lock.shield"
        case .sync: return "arrow.triangle.2.circlepath"
        case .intelligence: return "shippingbox"
        case .cache: return "internaldrive"
        case .oauth: return "key"
        case .vault: return "externaldrive"
        case .mcp: return "terminal"
        }
    }
}

@MainActor
final class UnlockStateModel: ObservableObject {
    @Published var isUnlocked = false
}

/// High-frequency Order Intelligence telemetry (CPU monitor, active pass status, backfill stats) isolated
/// from `AppState` so 2-second sampling and batch progress never re-render the rest of the app.
@MainActor
final class OrderIntelligenceStatusModel: ObservableObject {
    @Published var running = false
    @Published var status = ""
    @Published var progress: (done: Int, total: Int)? = nil
    @Published var backfillStats: OrderIntelligenceBackfillStats = .empty
    @Published var statsLoading = false
    @Published var cpuPercent: Double? = nil

    func setRunningIfChanged(_ newValue: Bool) {
        if running != newValue { running = newValue }
    }

    func setStatusIfChanged(_ newValue: String) {
        if status != newValue { status = newValue }
    }

    func setCPUPercentIfChanged(_ newValue: Double?) {
        let rounded = newValue.map { $0.rounded() }
        if cpuPercent != rounded { cpuPercent = rounded }
    }
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    let unlockState = UnlockStateModel()
    let orderIntelligence = OrderIntelligenceStatusModel()

    @Published var isUnlocked = false {
        didSet {
            if unlockState.isUnlocked != isUnlocked {
                unlockState.isUnlocked = isUnlocked
            }
        }
    }
    @Published var accounts: [MailAccount] = []
    @Published var settings: AppSettings = .default
    @Published var vaultURL: URL = Paths.defaultVaultURL
    @Published var statusMessage: String?
    @Published var errorMessage: String?
    @Published var pendingSends: [PendingSend] = []
    @Published var conflictMessage: String?
    @Published var lastMCPInstallPath: String?
    @Published var registry = VaultRegistry.empty
    @Published var pendingMerge: VaultMergeSession?
    @Published var lastSyncStatus: String = ""
    @Published var parkedInMenuBarNotice = false
    @Published var syncingAccountIDs: Set<UUID> = []
    @Published private(set) var queuedSyncAccountIDs: Set<UUID> = []
    private var progressWindows: [UUID: PendingProgress] = [:]
    private var syncQueue: [UUID] = []
    private var syncWorkers = 0
    @Published var accountSyncProgress: [UUID: String] = [:]
    @Published var accountSyncFraction: [UUID: Double] = [:]
    @Published var accountSyncIssue: [UUID: String] = [:]
    @Published var exportStatusByAccount: [UUID: MailboxExportStatus] = [:]
    private var exportTasks: [UUID: Task<Void, Never>] = [:]
    @Published var cacheRevision: Int = 0
    @Published var autoSyncPausedReason: String?
    /// Set by Settings… (⌘,); the main window consumes it and selects Settings.
    @Published var pendingSettingsOpen = false
    /// Settings page to show when `pendingSettingsOpen` is consumed; nil keeps the default.
    @Published var pendingSettingsPane: SettingsPane?
    /// Set by Search Mail… (⌘F); the main window consumes it and selects Search.
    @Published var pendingSearchOpen = false
    /// Set by Menu Bar when the user picks an account; the main window consumes it and selects that account.
    @Published var pendingAccountID: UUID?
    /// Set by Menu Bar when the user clicks Pending Sends; the main window consumes it and selects Pending.
    @Published var pendingPendingSendsOpen = false
    /// Incremented whenever the Global Search input should be focused.
    @Published var searchFocusRequest = 0
    /// Incremented when ⌘F is pressed while focus is inside an email reading pane.
    @Published var inMessageFindRequest = 0
    /// Optional NSWindow.windowNumber scoping the latest `inMessageFindRequest` to the key window.
    var inMessageFindWindowNumber: Int?
    /// A message link that arrived while locked or before the standalone window controller was ready.
    @Published var pendingMessageLink: MessageLink?
    /// Injected by the GUI app to open a `mailmcp://message` link in a standalone viewer window.
    var standaloneMessageOpener: ((MessageLink) -> Void)?
    @Published var messageOpenRequest: MessageOpenRequest?

    func requestInMessageFind(inWindowNumber: Int? = nil) {
        inMessageFindWindowNumber = inWindowNumber
        inMessageFindRequest += 1
    }
    @Published private var liveFolders: [UUID: [MailFolderCount]] = [:]
    private var cachedFolderLists: [UUID: (revision: Int, folders: [MailFolderCount])] = [:]
    private var folderRefreshDates: [UUID: Date] = [:]
    private var statsMemo: [UUID: AccountCacheStats] = [:]
    private var statsMemoRevision = -1
    private var statsRefresh: Task<Void, Never>?
    private var statsRefreshAgain = false
    @Published private(set) var statsGeneration = 0
    @Published var orderIntelligenceSettings: OrderIntelligenceSettings = OrderIntelligenceSettingsStore().load()
    @Published private(set) var orderIntelligenceRevision: Int = 0
    @Published private(set) var orderFeedbackRevision: Int = 0
    @Published private(set) var lastStateSyncSummary: String = ""

    var orderIntelligenceRunning: Bool { orderIntelligence.running }
    var orderIntelligenceStatus: String { orderIntelligence.status }
    var orderIntelligenceProgress: (done: Int, total: Int)? { orderIntelligence.progress }
    var orderIntelligenceBackfillStats: OrderIntelligenceBackfillStats { orderIntelligence.backfillStats }
    var orderIntelligenceStatsLoading: Bool { orderIntelligence.statsLoading }
    var orderIntelligenceCPUPercent: Double? { orderIntelligence.cpuPercent }

    /// In-memory cache of recent orders for the "Mark as Order" menu so SwiftUI context menus never read disk on main thread.
    private var promotionOrdersCache: [OrderRecord]? = nil
    private var promotionOrdersLoadTask: Task<Void, Never>? = nil

    var mcpAgentCount: Int { MCPActivityStore.shared.agentCount }

    var isTerminatingFromMenuBar = false

    private var stores: [UUID: VaultStore] = [:]
    private var watchers: [UUID: VaultSyncWatcher] = [:]
    private var stateWatchers: [UUID: VaultSyncWatcher] = [:]
    private var syncDebounce: Task<Void, Never>?
    private var stateSyncDebounce: Task<Void, Never>?
    private var cacheObserver: NSObjectProtocol?
    private var autoSyncTask: Task<Void, Never>?
    private var orderIntelligenceTask: Task<Void, Never>?
    private var orderIntelligenceTimer: Task<Void, Never>?
    private var orderIntelligenceStatsTask: Task<Void, Never>?
    private let orderCPUSampler = SystemCPUSampler()
    private var orderIdleTracker = SystemIdleWindowTracker()
    private var orderScreenObservers: [NSObjectProtocol] = []
    private var activeOrderPassIsBackgroundBackfill = false
    private var orderPassAbortReason: String? = nil
    private var hasRunOrderIntelligenceThisSession = false

    var vaultExists: Bool {
        !registry.vaults.isEmpty || FileManager.default.fileExists(atPath: Paths.defaultVaultURL.path)
    }

    var activeVaultID: UUID? { registry.activeID ?? registry.vaults.first?.id }

    var activeStore: VaultStore? {
        guard let activeVaultID else { return nil }
        return stores[activeVaultID]
    }

    var activeName: String {
        registry.active?.name ?? activeStore?.payload?.name ?? "Vault"
    }

    var mcpExposure: MCPExposure {
        registry.mcpExposure
    }

    func setMCPExposure(_ value: MCPExposure) {
        registry.mcpExposure = value
        persistRegistry()
        publishAccounts()
    }

    func settings(for account: MailAccount) -> AppSettings {
        if let store = try? storeOwning(accountID: account.id), let payload = store.payload {
            return payload.settings
        }
        return settings
    }

    var showsAllUnlockedVaults: Bool { mcpExposure == .allUnlocked }

    var unlockedVaults: [UnlockedVaultSummary] {
        registry.vaults.compactMap { descriptor in
            guard let payload = stores[descriptor.id]?.payload else { return nil }
            return UnlockedVaultSummary(id: descriptor.id, name: payload.name, accounts: payload.accounts)
        }
    }

    init() {
        registry = VaultRegistryStore.load()
        vaultURL = registry.active?.localURL ?? Paths.defaultVaultURL
        pendingSends = PendingSendStore.load()
        MCPActivityStore.shared.configurePersistence(
            persist: registry.persistToolHistory,
            limit: registry.toolHistoryLimit,
            loadExisting: true
        )
        cacheObserver = NotificationCenter.default.addObserver(
            forName: .mailboxCacheDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cacheRevision &+= 1
            }
        }
    }

    var keepRunningOnCommandQ: Bool {
        get { registry.keepRunningOnCommandQ }
        set {
            registry.keepRunningOnCommandQ = newValue
            persistRegistry()
            objectWillChange.send()
        }
    }

    var hideDockIconWhenClosed: Bool {
        get { registry.hideDockIconWhenClosed }
        set {
            registry.hideDockIconWhenClosed = newValue
            persistRegistry()
            objectWillChange.send()
            DockVisibilityController.sync(hideWhenClosed: newValue)
        }
    }

    var mcpConnectionSummary: String {
        MCPActivityStore.shared.connectionSummary(isUnlocked: isUnlocked)
    }

    var persistToolHistory: Bool {
        get { registry.persistToolHistory }
        set {
            registry.persistToolHistory = newValue
            persistRegistry()
            MCPActivityStore.shared.updatePersistence(persist: newValue, limit: registry.toolHistoryLimit)
            objectWillChange.send()
        }
    }

    var toolHistoryLimit: Int {
        get { persistToolHistory ? MCPCallLog.clampedLimit(registry.toolHistoryLimit) : MCPCallLog.defaultHistoryLimit }
        set {
            registry.toolHistoryLimit = MCPCallLog.clampedLimit(newValue)
            persistRegistry()
            MCPActivityStore.shared.updateHistoryLimit(registry.toolHistoryLimit)
            objectWillChange.send()
        }
    }

    func clearMCPToolHistory() {
        MCPActivityStore.shared.clearHistory()
    }

    func noteCommandQParked() {
        parkedInMenuBarNotice = true
        statusMessage = "MailMCP is still running in the menu bar. Quit from there to disconnect agents."
    }

    func requestMenuBarQuit() {
        isTerminatingFromMenuBar = true
        NSApp.terminate(nil)
    }

    func createVault(passphrase: String, name: String = "Personal") throws {
        let id = UUID()
        let url = Paths.localVaultURL(id: id)
        let store = VaultStore(vaultURL: url)
        try store.create(passphrase: passphrase, name: name, vaultID: id, at: url)
        stores[id] = store
        let defaultSyncPath: String? = (Paths.isICloudDriveAvailable || registry.cloudSyncRootPath != nil)
            ? Paths.defaultVaultSyncFolder(vaultName: name, customRootPath: registry.cloudSyncRootPath).path
            : nil
        if let defaultSyncPath {
            try? store.mutate { payload in
                payload.settings.syncFolderPath = defaultSyncPath
            }
        }
        registry.upsert(
            VaultDescriptor(
                id: id,
                name: name,
                localPath: url.path,
                syncPath: defaultSyncPath,
                lastSyncedHash: store.lastWrittenHash,
                lastSyncAt: nil,
                lastSyncStatus: ""
            )
        )
        registry.activeID = id
        persistRegistry()
        applyUnlockedState()
        if defaultSyncPath != nil {
            _ = try? syncNow(vaultID: id)
        }
    }

    func unlock(passphrase: String, vaultID: UUID? = nil) throws {
        let descriptor: VaultDescriptor
        if let vaultID, let match = registry.descriptor(id: vaultID) {
            descriptor = match
        } else if let active = registry.active {
            descriptor = active
        } else if FileManager.default.fileExists(atPath: Paths.defaultVaultURL.path) {
            try importVault(from: Paths.defaultVaultURL, passphrase: passphrase)
            return
        } else {
            throw MailMCPError.vaultNotFound
        }
        try unlockDescriptor(descriptor, passphrase: passphrase)
    }

    func importVault(from url: URL, passphrase: String) throws {
        let fileURL = url.standardizedFileURL
        if let existing = registry.vaults.first(where: {
            URL(fileURLWithPath: $0.localPath).standardizedFileURL == fileURL
        }) {
            try unlockDescriptor(existing, passphrase: passphrase)
            return
        }

        let store = VaultStore(vaultURL: fileURL)
        try store.unlock(passphrase: passphrase, at: fileURL)
        try store.ensureIdentity(defaultID: store.payload?.vaultID ?? UUID(), defaultName: store.payload?.name ?? "Personal")
        let id = store.payload?.vaultID ?? UUID()
        stores[id] = store

        if var existing = registry.descriptor(id: id) {
            existing.localPath = fileURL.path
            existing.name = store.payload?.name ?? existing.name
            existing.lastSyncedHash = store.lastWrittenHash
            registry.upsert(existing)
        } else {
            registry.upsert(
                VaultDescriptor(
                    id: id,
                    name: store.payload?.name ?? "Personal",
                    localPath: fileURL.path,
                    syncPath: nil,
                    lastSyncedHash: store.lastWrittenHash,
                    lastSyncAt: nil,
                    lastSyncStatus: ""
                )
            )
        }
        registry.activeID = id
        persistRegistry()
        applyUnlockedState()
    }

    func exportVault(to url: URL) throws {
        guard let store = activeStore else { throw MailMCPError.vaultLocked }
        try store.export(to: url)
        statusMessage = "Vault exported."
    }

    /// IMAP mailboxes of the active vault that sign in with an app password.
    var appPasswordAccounts: [MailAccount] {
        activeStore?.payload?.accounts.filter { $0.imap != nil } ?? []
    }

    /// Writes the active vault's app passwords as a plain-text file only its owner can read. Not offered to agents.
    @discardableResult
    func exportAppPasswords(to url: URL) throws -> Int {
        let accounts = appPasswordAccounts
        guard !accounts.isEmpty else { throw MailMCPError.invalidInput("This vault has no mailboxes that use an app password.") }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
        guard fileManager.createFile(
            atPath: url.path,
            contents: Data(IMAPAccountExporter.export(accounts).utf8),
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw MailMCPError.invalidInput("Couldn't write \(url.lastPathComponent).")
        }
        return accounts.count
    }

    func switchActiveVault(_ id: UUID) throws {
        guard stores[id]?.isUnlocked == true else {
            throw MailMCPError.vaultLocked
        }
        registry.activeID = id
        persistRegistry()
        applyUnlockedState()
    }

    func renameActiveVault(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MailMCPError.invalidInput("Vault name cannot be empty.")
        }
        try mutateActive { $0.name = trimmed }
        if let id = activeVaultID, var descriptor = registry.descriptor(id: id) {
            descriptor.name = trimmed
            registry.upsert(descriptor)
            persistRegistry()
        }
        applyUnlockedState(preserveStatus: true)
        statusMessage = "Vault renamed."
    }

    func lockVault(_ id: UUID) {
        stores[id]?.lock()
        stores.removeValue(forKey: id)
        stopWatcher(id)
        if registry.activeID == id {
            registry.activeID = stores.keys.first
            persistRegistry()
        }
        if stores.isEmpty {
            isUnlocked = false
            accounts = []
            statusMessage = "Vault locked."
            stopAllWatchers()
        } else {
            applyUnlockedState()
            statusMessage = "Locked \(registry.descriptor(id: id)?.name ?? "vault")."
        }
    }

    func lock() {
        for id in Array(stores.keys) {
            stores[id]?.lock()
        }
        stores.removeAll()
        isUnlocked = false
        accounts = []
        statusMessage = "Vault locked."
        stopAllWatchers()
        stopAutoSyncScheduler()
        stopOrderIntelligenceScheduler()
        cancelAllExports()
    }

    func forgetDeviceKey() throws {
        guard let store = activeStore, let id = store.vaultID else {
            throw MailMCPError.vaultLocked
        }
        try store.forgetDeviceKey()
        stores.removeValue(forKey: id)
        if stores.isEmpty {
            isUnlocked = false
            accounts = []
        } else if registry.activeID == id {
            registry.activeID = stores.keys.first
            persistRegistry()
            applyUnlockedState()
        }
        stopWatcher(id)
        statusMessage = "Forgot Keychain wrap for this Mac."
    }

    func removeVaultReference(_ id: UUID) {
        lockVault(id)
        registry.vaults.removeAll { $0.id == id }
        if registry.activeID == id {
            registry.activeID = registry.vaults.first?.id
        }
        persistRegistry()
        if stores.isEmpty {
            isUnlocked = false
            accounts = []
        } else {
            applyUnlockedState()
        }
        statusMessage = "Removed vault from this Mac. The file was not deleted."
    }

    func changePassphrase(current: String, next: String) throws {
        guard let store = activeStore else { throw MailMCPError.vaultLocked }
        try store.changePassphrase(current: current, next: next)
        statusMessage = "Passphrase updated."
    }

    func addIMAPAccount(_ account: MailAccount) throws {
        try mutateActive { payload in
            payload.accounts.removeAll { $0.email.caseInsensitiveCompare(account.email) == .orderedSame && $0.provider == .imap }
            payload.accounts.append(account)
        }
        applyUnlockedState()
    }

    @discardableResult
    func importIMAPAccounts(fromFile url: URL, replaceExisting: Bool = false) throws -> IMAPImportResult {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try importIMAPAccounts(from: text, replaceExisting: replaceExisting)
    }

    @discardableResult
    func importIMAPAccounts(from text: String, replaceExisting: Bool = false) throws -> IMAPImportResult {
        let drafts = IMAPAccountImporter.parse(text)
        guard !drafts.isEmpty else {
            throw MailMCPError.invalidInput("No email/password pairs found in the import file.")
        }
        var result = IMAPImportResult(added: [], replaced: [], skipped: [], errors: [])
        try mutateActive { payload in
            let existing = Set(
                payload.accounts
                    .filter { $0.provider == .imap }
                    .map { $0.email.lowercased() }
            )
            for draft in drafts {
                do {
                    let account = try IMAPAccountImporter.account(from: draft)
                    let email = account.email.lowercased()
                    if existing.contains(email), !replaceExisting {
                        result.skipped.append(account.email)
                        continue
                    }
                    payload.accounts.removeAll {
                        $0.email.caseInsensitiveCompare(account.email) == .orderedSame && $0.provider == .imap
                    }
                    payload.accounts.append(account)
                    if existing.contains(email) {
                        result.replaced.append(account.email)
                    } else {
                        result.added.append(account.email)
                    }
                } catch {
                    result.errors.append("\(draft.email): \(error.localizedDescription)")
                }
            }
        }
        applyUnlockedState(preserveStatus: true)
        statusMessage = "Imported \(result.added.count) mailbox(es). Skipped \(result.skipped.count) already in the vault."
        return result
    }

    func updateAccount(_ account: MailAccount) throws {
        let store = try storeOwning(accountID: account.id)
        try store.mutate { payload in
            if let index = payload.accounts.firstIndex(where: { $0.id == account.id }) {
                payload.accounts[index] = account
            }
        }
        applyUnlockedState()
    }

    func addOAuthAccount(provider: MailProviderKind, tokens: OAuthTokens, email: String) throws {
        try mutateActive { payload in
            payload.accounts.removeAll { $0.email.caseInsensitiveCompare(email) == .orderedSame && $0.provider == provider }
            payload.accounts.append(
                MailAccount(provider: provider, email: email, displayName: email, oauth: tokens)
            )
        }
        applyUnlockedState()
    }

    func updateTokens(accountID: UUID, tokens: OAuthTokens) {
        guard let store = try? storeOwning(accountID: accountID) else { return }
        try? store.mutate { payload in
            if let index = payload.accounts.firstIndex(where: { $0.id == accountID }) {
                payload.accounts[index].oauth = tokens
                payload.accounts[index].lastError = nil
            }
        }
        applyUnlockedState(preserveStatus: true)
    }

    func setAccountError(accountID: UUID, message: String?) {
        guard let store = try? storeOwning(accountID: accountID) else { return }
        try? store.mutate { payload in
            if let index = payload.accounts.firstIndex(where: { $0.id == accountID }) {
                payload.accounts[index].lastError = message
            }
        }
        applyUnlockedState(preserveStatus: true)
    }

    func removeAccount(_ id: UUID) throws {
        cancelMailboxExport(accountID: id)
        let store = try storeOwning(accountID: id)
        try store.mutate { payload in
            payload.accounts.removeAll { $0.id == id }
        }
        MailboxCacheStore.shared.clearAll(accountID: id, keepRemoved: false)
        applyUnlockedState()
    }

    /// Copies a mailbox, sign-in included, into another unlocked vault and leaves the original where it is. The copy
    /// gets its own id, so the two never share cache or sync state; it starts uncached and follows the destination
    /// vault's settings.
    func copyAccount(_ id: UUID, toVault target: UUID) throws {
        let source = try storeOwning(accountID: id)
        guard let destination = stores[target], destination.isUnlocked else { throw MailMCPError.vaultLocked }
        guard source !== destination, var copy = source.payload?.accounts.first(where: { $0.id == id }) else { return }
        if destination.payload?.accounts.contains(where: {
            $0.provider == copy.provider && $0.email.caseInsensitiveCompare(copy.email) == .orderedSame
        }) == true {
            throw MailMCPError.invalidInput("\(copy.email) is already in \(destination.payload?.name ?? "that vault").")
        }
        copy.id = UUID()
        copy.createdAt = Date()
        copy.lastError = nil
        try destination.mutate { payload in
            payload.accounts.append(copy)
        }
        applyUnlockedState()
        statusMessage = "Copied \(copy.email) to \(destination.payload?.name ?? "the other vault")."
    }

    func moveAccounts(in vaultID: UUID, fromOffsets: IndexSet, toOffset: Int) throws {
        guard let store = stores[vaultID], let current = store.payload?.accounts else {
            throw MailMCPError.vaultLocked
        }
        var reordered = current
        reordered.move(fromOffsets: fromOffsets, toOffset: toOffset)
        try store.mutate { payload in
            payload.accounts = reordered
        }
        applyUnlockedState(preserveStatus: true)
    }

    func account(id: UUID) -> MailAccount? {
        unlockedVaults.flatMap(\.accounts).first { $0.id == id }
    }

    func updateSettings(_ body: (inout AppSettings) -> Void) throws {
        try mutateActive { payload in
            body(&payload.settings)
        }
        applyUnlockedState(preserveStatus: true)
        startWatchers()
    }

    func setSyncFolder(_ url: URL) throws {
        guard let id = activeVaultID, let store = activeStore else {
            throw MailMCPError.vaultLocked
        }
        try mutateActive { payload in
            payload.settings.syncFolderPath = url.path
        }
        var descriptor = registry.descriptor(id: id) ?? VaultDescriptor(
            id: id,
            name: store.payload?.name ?? "Personal",
            localPath: store.vaultURL.path,
            syncPath: url.path,
            lastSyncedHash: "",
            lastSyncAt: nil,
            lastSyncStatus: ""
        )
        descriptor.syncPath = url.path
        registry.upsert(descriptor)
        persistRegistry()
        applyUnlockedState()
        startWatchers()
        try syncNow(vaultID: id)
        statusMessage = "Vault will sync from \(url.path)"
    }

    @discardableResult
    func syncNow(vaultID: UUID? = nil) throws -> VaultSyncResult {
        let id = vaultID ?? activeVaultID
        guard let id, let store = stores[id], store.isUnlocked else {
            throw MailMCPError.vaultLocked
        }
        guard var descriptor = registry.descriptor(id: id) else {
            throw MailMCPError.vaultNotFound
        }
        let folder = descriptor.syncPath ?? store.payload?.settings.syncFolderPath
        guard let folder, !folder.isEmpty else {
            let result = VaultSyncResult(
                outcome: .noReplica,
                localHash: store.lastWrittenHash,
                replicaHash: "",
                message: "Choose an iCloud Drive, Dropbox, or sync folder first."
            )
            lastSyncStatus = result.message
            descriptor.lastSyncStatus = result.message
            registry.upsert(descriptor)
            persistRegistry()
            return result
        }
        let replica = descriptor.replicaURL
            ?? URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("MailMCP.vault")

        let result = try VaultSync.reconcile(
            localURL: store.vaultURL,
            replicaURL: replica,
            lastSyncedHash: descriptor.lastSyncedHash
        )
        switch result.outcome {
        case .pushed, .unchanged:
            descriptor.lastSyncedHash = result.localHash
            descriptor.lastSyncAt = Date()
            descriptor.lastSyncStatus = result.message
        case .pulled:
            try store.reloadFromLocalFile()
            descriptor.lastSyncedHash = result.replicaHash
            descriptor.lastSyncAt = Date()
            descriptor.lastSyncStatus = result.message
        case .conflict:
            let incoming = try store.unpackReplica(at: replica)
            if let current = store.payload, VaultMerge.preview(current: current, incoming: incoming).isNoOp {
                if incoming.generation > current.generation {
                    try VaultSync.copyAtomically(from: replica, to: store.vaultURL)
                    try store.reloadFromLocalFile()
                    descriptor.lastSyncedHash = result.replicaHash
                    descriptor.lastSyncStatus = "Kept the newer identical vault copy."
                } else {
                    try VaultSync.copyAtomically(from: store.vaultURL, to: replica)
                    descriptor.lastSyncedHash = result.localHash
                    descriptor.lastSyncStatus = "Replaced the older identical vault copy."
                }
                descriptor.lastSyncAt = Date()
                lastSyncStatus = descriptor.lastSyncStatus
            } else {
                presentMerge(store: store, incoming: incoming, incomingURL: replica, isReplicaConflict: true)
                descriptor.lastSyncStatus = result.message
            }
        case .noReplica:
            descriptor.lastSyncStatus = result.message
        }
        registry.upsert(descriptor)
        persistRegistry()
        lastSyncStatus = result.message
        if result.outcome == .pulled {
            applyUnlockedState(preserveStatus: true)
        }
        syncVaultStateNow(vaultID: id)
        statusMessage = result.message
        return result
    }

    // MARK: - Obsidian-style iCloud Root, Cross-Device State Sync, Launch at Login & Order Intelligence

    var cloudSyncRootURL: URL {
        Paths.effectiveCloudRootURL(customPath: registry.cloudSyncRootPath)
    }

    func setCloudSyncRoot(_ url: URL?) {
        registry.cloudSyncRootPath = url?.path
        persistRegistry()
        statusMessage = url == nil
            ? "Default sync folder reset to iCloud Drive/MailMCP"
            : "Default sync root set to \(url!.path)"
    }

    func enableDefaultICloudSync(vaultID: UUID? = nil) throws {
        let id = vaultID ?? activeVaultID
        guard let id, let descriptor = registry.descriptor(id: id) else {
            throw MailMCPError.vaultNotFound
        }
        let target = Paths.defaultVaultSyncFolder(vaultName: descriptor.name, customRootPath: registry.cloudSyncRootPath)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try setSyncFolder(target)
    }

    func setLaunchAtLogin(_ enabled: Bool) throws {
        try LaunchAtLogin.setEnabled(enabled)
        objectWillChange.send()
        statusMessage = enabled ? "MailMCP will open at login." : "Removed MailMCP from login items."
    }

    func syncVaultStateNow(vaultID: UUID? = nil) {
        let targetIDs: [UUID] = vaultID.map { [$0] } ?? Array(stores.keys)
        let deviceID = registry.deviceID
        var jobs: [(vaultID: UUID, accountIDs: [UUID], stateDir: URL, key: SymmetricKey)] = []
        for id in targetIDs {
            guard let store = stores[id],
                  let key = store.key,
                  let payload = store.payload,
                  let descriptor = registry.descriptor(id: id),
                  let stateDir = descriptor.stateDirectoryURL else { continue }
            jobs.append((id, payload.accounts.map(\.id), stateDir, key))
        }
        guard !jobs.isEmpty else { return }

        Task.detached(priority: .utility) {
            var totalDevices = 0
            var totalAnalyses = 0
            var totalTags = 0
            var totalSkipped = 0
            for job in jobs {
                if let summary = try? VaultStateSync.syncVaultState(
                    vaultID: job.vaultID,
                    accountIDs: job.accountIDs,
                    stateDirectory: job.stateDir,
                    deviceID: deviceID,
                    key: job.key
                ) {
                    totalDevices += summary.deviceFilesRead
                    totalAnalyses += summary.mergedAnalyses
                    totalTags += summary.mergedTags
                    totalSkipped += summary.skippedFiles
                }
            }
            let summaryLine: String = {
                var parts = ["\(totalAnalyses) AI analyses", "\(totalTags) tags"]
                if totalDevices > 0 { parts.append("\(totalDevices) device file\(totalDevices == 1 ? "" : "s")") }
                if totalSkipped > 0 { parts.append("\(totalSkipped) skipped") }
                return "Synced state (" + parts.joined(separator: ", ") + ")"
            }()
            await MainActor.run {
                if self.lastStateSyncSummary != summaryLine {
                    self.lastStateSyncSummary = summaryLine
                }
                if totalAnalyses > 0 {
                    self.orderIntelligenceRevision &+= 1
                }
            }
        }
    }

    private func handleExternalStateChange(vaultID: UUID) {
        stateSyncDebounce?.cancel()
        stateSyncDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            self?.syncVaultStateNow(vaultID: vaultID)
        }
    }

    var isOrderIntelligenceAvailable: Bool {
        OrderAnalyzerFactory.makeDefault().isAvailable
    }

    var orderIntelligenceAvailability: String {
        OrderAnalyzerFactory.makeDefault().availabilityMessage
    }

    func updateOrderIntelligenceSettings(_ updated: OrderIntelligenceSettings) {
        orderIntelligenceSettings = updated
        OrderIntelligenceSettingsStore().save(updated)
        if !updated.enabled {
            orderIntelligenceTask?.cancel()
            orderIntelligence.setRunningIfChanged(false)
            orderIntelligence.progress = nil
            orderIntelligence.setStatusIfChanged("Off")
        } else {
            startOrderIntelligenceScheduler(forceRestart: true)
        }
    }

    var orderIntelligenceCachedCount: Int {
        let _ = orderIntelligenceRevision
        return OrderAICacheStore().loadAll().count
    }

    func markEmailAsOrder(
        accountID: UUID,
        messageID: String,
        targetOrder: OrderRecord? = nil
    ) {
        let store = OrderFeedbackStore()
        store.promoteEmail(
            accountID: accountID,
            messageID: messageID,
            targetAnchorEmailKey: targetOrder?.emails.first?.id,
            deviceID: registry.deviceID
        )
        orderFeedbackRevision &+= 1
        if let targetOrder {
            statusMessage = "Added email to \(targetOrder.merchant) order."
        } else {
            statusMessage = "Marked email as an order."
        }
        syncVaultStateNow()
    }

    func updatePromotionOrdersCache(_ orders: [OrderRecord]) {
        promotionOrdersCache = Array(orders.prefix(24))
    }

    func preloadPromotionOrdersIfNeeded() {
        guard promotionOrdersCache == nil, promotionOrdersLoadTask == nil else { return }
        promotionOrdersLoadTask = Task.detached(priority: .utility) {
            let cache = OrderListCacheStore()
            let orders = cache.load(timeRange: .days30, includeSpam: true)?.orders
                ?? cache.load(timeRange: .days90, includeSpam: true)?.orders
                ?? []
            let slice = Array(orders.prefix(24))
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.promotionOrdersCache == nil {
                    self.promotionOrdersCache = slice
                }
                self.promotionOrdersLoadTask = nil
            }
        }
    }

    func recentCachedOrdersForPromotion(limit: Int = 12) -> [OrderRecord] {
        if let cached = promotionOrdersCache {
            return Array(cached.prefix(limit))
        }
        preloadPromotionOrdersIfNeeded()
        return []
    }

    var isOrderIntelligencePaused: Bool {
        orderIntelligenceSettings.isPaused()
    }

    func pauseOrderIntelligence(hours: Int = 6) {
        var updated = orderIntelligenceSettings
        let until = Date().addingTimeInterval(TimeInterval(hours) * 3600)
        updated.pausedUntil = until
        orderIntelligenceSettings = updated
        OrderIntelligenceSettingsStore().save(updated)

        if orderIntelligence.running {
            orderPassAbortReason = "Paused until \(until.formatted(date: .omitted, time: .shortened))"
            orderIntelligenceTask?.cancel()
            orderIntelligenceTask = nil
            orderIntelligence.setRunningIfChanged(false)
            orderIntelligence.progress = nil
            activeOrderPassIsBackgroundBackfill = false
        }
        orderIntelligence.setStatusIfChanged("Paused until \(until.formatted(date: .omitted, time: .shortened))")
    }

    func resumeOrderIntelligence() {
        var updated = orderIntelligenceSettings
        updated.pausedUntil = nil
        orderIntelligenceSettings = updated
        OrderIntelligenceSettingsStore().save(updated)
        orderIntelligence.setStatusIfChanged("Waiting for idle…")
        startOrderIntelligenceScheduler(forceRestart: true)
    }

    /// Quickly computes all-time analyzed vs. remaining candidate counts via SQLite summaries only (no `.eml` reads).
    func refreshOrderIntelligenceBackfillStats() {
        guard isUnlocked else { return }
        let allAccounts = unlockedVaults.flatMap(\.accounts)
        guard !allAccounts.isEmpty else {
            orderIntelligence.backfillStats = .empty
            return
        }
        orderIntelligenceStatsTask?.cancel()
        orderIntelligence.statsLoading = true
        orderIntelligenceStatsTask = Task.detached(priority: .utility) {
            let source = LocalOrderMailSource()
            let summaries = (try? source.fetchAllOrderSummaries(
                accounts: allAccounts,
                after: nil,
                includeSpam: true
            )) ?? []
            let computed = OrderIntelligenceRunner.computeBackfillStats(
                summaries: summaries,
                aiCacheStore: OrderAICacheStore()
            ).stats
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.orderIntelligence.backfillStats = computed
                self.orderIntelligence.statsLoading = false
            }
        }
    }

    /// Triggers an initial recent-30d Apple Intelligence pass when opening the Orders page if enabled and not yet run this session (or never run before).
    func runOrderIntelligenceOnOrdersOpenIfNeeded() {
        guard isUnlocked, orderIntelligenceSettings.enabled, isOrderIntelligenceAvailable else { return }
        guard !orderIntelligence.running, !orderIntelligenceSettings.isPaused() else { return }
        if orderIntelligenceSettings.analyzeRecentOnOpen && !hasRunOrderIntelligenceThisSession {
            runOrderIntelligencePass(heavy: false)
            return
        }
        Task.detached(priority: .utility) {
            let neverRunBefore = OrderAICacheStore().loadAll().isEmpty
            guard neverRunBefore else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.orderIntelligence.running, !self.orderIntelligenceSettings.isPaused() else { return }
                self.runOrderIntelligencePass(heavy: false)
            }
        }
    }

    func runOrderIntelligencePass(heavy: Bool, ignoreScheduleWindow: Bool = false) {
        guard isUnlocked else { return }
        guard !orderIntelligence.running else { return }
        let analyzer = OrderAnalyzerFactory.makeDefault()
        guard orderIntelligenceSettings.enabled, analyzer.isAvailable else {
            orderIntelligence.setStatusIfChanged(orderIntelligenceSettings.enabled ? analyzer.availabilityMessage : "Off")
            return
        }
        hasRunOrderIntelligenceThisSession = true

        let currentSettings = orderIntelligenceSettings
        let enforceBackgroundGuard = heavy && !ignoreScheduleWindow
        if enforceBackgroundGuard {
            let now = Date()
            if let deferReason = OrderIntelligenceSchedulePolicy.backfillStartDeferReason(
                settings: currentSettings,
                now: now,
                powerDeferReason: PowerState.deferReason(),
                cpuPercent: orderIdleTracker.latestCPUPercent,
                isDisplayAsleepOrLocked: orderIdleTracker.isDisplayAsleepOrLocked,
                sustainedLowCPUSeconds: orderIdleTracker.sustainedLowCPUSeconds(at: now)
            ) {
                orderIntelligence.setStatusIfChanged(deferReason)
                return
            }
        }

        let allAccounts = unlockedVaults.flatMap(\.accounts)
        guard !allAccounts.isEmpty else { return }
        let deviceID = registry.deviceID
        let cutoff: Date? = heavy ? nil : OrdersTimeRange.days30.cutoffDate()
        let batchLimit = heavy ? currentSettings.maxHeavyBatchSize : currentSettings.maxRecentBatchSize

        orderIntelligence.setRunningIfChanged(true)
        activeOrderPassIsBackgroundBackfill = enforceBackgroundGuard
        orderPassAbortReason = nil
        orderIntelligence.progress = nil
        orderIntelligence.setStatusIfChanged(heavy ? "Running historical backfill…" : "Analyzing recent orders…")

        orderIntelligenceTask = Task.detached(priority: heavy ? .background : .utility) {
            let source = LocalOrderMailSource()
            let aiCacheStore = OrderAICacheStore()

            // Unlimited rule-pre-filtered SQLite summary scan (newest-first) to count progress & skip already-cached `.eml` reads
            let summaries = (try? source.fetchAllOrderSummaries(
                accounts: allAccounts,
                after: cutoff,
                includeSpam: true
            )) ?? []

            let (computedStats, pendingSummaries) = OrderIntelligenceRunner.computeBackfillStats(
                summaries: summaries,
                aiCacheStore: aiCacheStore
            )
            if heavy {
                await MainActor.run { [weak self] in
                    self?.orderIntelligence.backfillStats = computedStats
                }
            }

            let slice = Array(pendingSummaries.prefix(batchLimit))
            let batchInputs = (try? source.loadEmailInputs(for: slice, accounts: allAccounts)) ?? []

            let summary = await OrderIntelligenceRunner.runBatch(
                candidates: batchInputs,
                deviceID: deviceID,
                maxBatch: batchLimit,
                analyzer: analyzer,
                aiCacheStore: aiCacheStore,
                shouldContinue: {
                    if enforceBackgroundGuard {
                        return OrderIntelligenceSchedulePolicy.backfillContinueDeferReason(
                            settings: OrderIntelligenceSettingsStore().load(),
                            powerDeferReason: PowerState.deferReason(),
                            cpuPercent: nil
                        )
                    }
                    return nil
                },
                onProgress: { done, total in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.orderIntelligence.progress = (done, total)
                        self.orderIntelligence.setStatusIfChanged("Analyzing · \(done)/\(total)")
                        if self.orderIntelligence.backfillStats.totalCandidates > 0 {
                            let newAnalyzed = min(
                                self.orderIntelligence.backfillStats.totalCandidates,
                                self.orderIntelligence.backfillStats.analyzedCount + 1
                            )
                            self.orderIntelligence.backfillStats.analyzedCount = newAnalyzed
                            self.orderIntelligence.backfillStats.remainingCount = max(
                                0,
                                self.orderIntelligence.backfillStats.totalCandidates - newAnalyzed
                            )
                        }
                    }
                }
            )

            await MainActor.run { [weak self] in
                guard let self else { return }
                let externalAbort = self.orderPassAbortReason
                self.orderIntelligence.setRunningIfChanged(false)
                self.activeOrderPassIsBackgroundBackfill = false
                self.orderPassAbortReason = nil
                self.orderIntelligence.progress = nil
                if summary.analyzedCount > 0 {
                    self.orderIntelligenceRevision &+= 1
                    self.syncVaultStateNow()
                }
                self.refreshOrderIntelligenceBackfillStats()

                if let externalAbort {
                    self.orderIntelligence.setStatusIfChanged(externalAbort)
                } else if let deferReason = summary.deferReason {
                    self.orderIntelligence.setStatusIfChanged(deferReason)
                } else if pendingSummaries.count <= summary.analyzedCount {
                    self.orderIntelligence.setStatusIfChanged("All caught up")
                } else if summary.analyzedCount > 0 {
                    let rem = max(0, pendingSummaries.count - summary.analyzedCount)
                    self.orderIntelligence.setStatusIfChanged("Analyzed \(summary.analyzedCount) (\(rem) remaining)")
                } else {
                    self.orderIntelligence.setStatusIfChanged("Idle")
                }
            }
        }
    }

    private func startOrderIntelligenceScheduler(forceRestart: Bool = false) {
        if !forceRestart, orderIntelligenceTimer != nil { return }
        stopOrderIntelligenceScheduler()
        guard isUnlocked, orderIntelligenceSettings.enabled, isOrderIntelligenceAvailable else { return }

        // Observe display sleep/wake and screen lock/unlock for immediate idle detection
        let wsCenter = NSWorkspace.shared.notificationCenter
        let distCenter = DistributedNotificationCenter.default()
        orderScreenObservers = [
            wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.orderIdleTracker.isDisplayAsleepOrLocked = true }
            },
            wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.orderIdleTracker.isDisplayAsleepOrLocked = false }
            },
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.orderIdleTracker.isDisplayAsleepOrLocked = true }
            },
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.orderIdleTracker.isDisplayAsleepOrLocked = false }
            }
        ]

        // Seed initial CPU tick baseline & compute all-time remaining stats
        _ = orderCPUSampler.samplePercent()
        refreshOrderIntelligenceBackfillStats()

        orderIntelligenceTimer = Task { [weak self] in
            // Initial gentle recent-30d enrichment shortly after unlock when analyzeRecentOnOpen is enabled (or first-ever run)
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, let self, self.isUnlocked else { return }
            if !self.orderIntelligenceSettings.isPaused() {
                let shouldRun: Bool
                if self.orderIntelligenceSettings.analyzeRecentOnOpen {
                    shouldRun = true
                } else {
                    shouldRun = await Task.detached(priority: .utility) {
                        OrderAICacheStore().loadAll().isEmpty
                    }.value
                }
                if shouldRun, !Task.isCancelled, self.isUnlocked {
                    self.runOrderIntelligencePass(heavy: false)
                }
            }

            // Lightweight 2-second CPU & idle monitor:
            // - Immediately aborts active background backfill if CPU spikes > abortCPUThresholdPercent (50%)
            // - Automatically starts all-time backfill when plugged in + (screen asleep/locked OR CPU <= 25% for 60s)
            var tickCount = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, self.isUnlocked, self.orderIntelligenceSettings.enabled else { continue }
                tickCount += 1

                let now = Date()
                let settings = self.orderIntelligenceSettings
                let cpu = self.orderCPUSampler.samplePercent()
                self.orderIntelligence.setCPUPercentIfChanged(cpu)
                if let cpu {
                    self.orderIdleTracker.recordSample(
                        cpuPercent: cpu,
                        at: now,
                        lowThreshold: settings.startCPUThresholdPercent
                    )
                }

                // Clear expired 6-hour pause automatically
                if let until = settings.pausedUntil, until <= now {
                    var cleared = settings
                    cleared.pausedUntil = nil
                    self.orderIntelligenceSettings = cleared
                    OrderIntelligenceSettingsStore().save(cleared)
                }

                if self.orderIntelligence.running {
                    if self.activeOrderPassIsBackgroundBackfill,
                       let abortReason = OrderIntelligenceSchedulePolicy.backfillContinueDeferReason(
                        settings: self.orderIntelligenceSettings,
                        now: now,
                        powerDeferReason: PowerState.deferReason(),
                        cpuPercent: cpu
                       ) {
                        self.orderPassAbortReason = abortReason
                        self.orderIntelligenceTask?.cancel()
                    }
                    continue
                }

                // Periodically refresh all-time candidate stats every ~5 minutes while idle
                if tickCount % 150 == 0 {
                    self.refreshOrderIntelligenceBackfillStats()
                }

                let remaining = self.orderIntelligence.backfillStats.remainingCount
                if self.orderIntelligence.backfillStats.updatedAt != .distantPast && remaining == 0 {
                    if !self.orderIntelligenceSettings.isPaused() {
                        self.orderIntelligence.setStatusIfChanged("All caught up")
                    }
                    continue
                }

                if let deferReason = OrderIntelligenceSchedulePolicy.backfillStartDeferReason(
                    settings: self.orderIntelligenceSettings,
                    now: now,
                    powerDeferReason: PowerState.deferReason(),
                    cpuPercent: cpu,
                    isDisplayAsleepOrLocked: self.orderIdleTracker.isDisplayAsleepOrLocked,
                    sustainedLowCPUSeconds: self.orderIdleTracker.sustainedLowCPUSeconds(at: now)
                ) {
                    self.orderIntelligence.setStatusIfChanged(deferReason)
                } else if remaining > 0 {
                    self.runOrderIntelligencePass(heavy: true, ignoreScheduleWindow: false)
                }
            }
        }
    }

    private func stopOrderIntelligenceScheduler() {
        for obs in orderScreenObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        orderScreenObservers.removeAll()
        orderIntelligenceTimer?.cancel()
        orderIntelligenceTimer = nil
        orderIntelligenceStatsTask?.cancel()
        orderIntelligenceStatsTask = nil
        orderIntelligenceTask?.cancel()
        orderIntelligenceTask = nil
        orderIntelligence.setRunningIfChanged(false)
        activeOrderPassIsBackgroundBackfill = false
        orderPassAbortReason = nil
        orderIntelligence.progress = nil
        hasRunOrderIntelligenceThisSession = false
    }

    func prepareMerge(from url: URL, passphrase: String) throws {
        guard let store = activeStore else {
            throw MailMCPError.vaultLocked
        }
        let incoming = try store.unpackFile(at: url, passphrase: passphrase)
        presentMerge(store: store, incoming: incoming, incomingURL: url, isReplicaConflict: false)
    }

    func applyPendingMerge() throws {
        guard let session = pendingMerge,
              let store = stores[session.vaultID],
              let current = store.payload else {
            throw MailMCPError.vaultLocked
        }
        let merged = VaultMerge.apply(
            current: current,
            incoming: session.incomingPayload,
            accountChoices: session.accountChoices,
            settingsChoice: session.settingsChoice
        )
        try store.replacePayload(merged)
        if var descriptor = registry.descriptor(id: session.vaultID) {
            descriptor.name = merged.name
            if session.isReplicaConflict, let replica = descriptor.replicaURL {
                try VaultSync.copyAtomically(from: store.vaultURL, to: replica)
                descriptor.lastSyncedHash = store.lastWrittenHash
                descriptor.lastSyncAt = Date()
                descriptor.lastSyncStatus = "Merged both copies."
                lastSyncStatus = descriptor.lastSyncStatus
            }
            registry.upsert(descriptor)
            persistRegistry()
        }
        pendingMerge = nil
        applyUnlockedState()
        statusMessage = "Merged vault."
    }

    func cancelMerge() {
        pendingMerge = nil
    }

    func updateMergeChoice(accountKey: String, choice: MergeChoice) {
        guard var session = pendingMerge else { return }
        session.accountChoices[accountKey] = choice
        pendingMerge = session
    }

    func updateMergeSettingsChoice(_ choice: MergeChoice) {
        guard var session = pendingMerge else { return }
        session.settingsChoice = choice
        pendingMerge = session
    }

    func handleExternalReload(vaultID: UUID) {
        syncDebounce?.cancel()
        syncDebounce = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            do {
                _ = try syncNow(vaultID: vaultID)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func provider(for account: MailAccount) throws -> any MailProviding {
        let base = try MailProviderFactory.make(account: account) { [weak self] tokens in
            self?.updateTokens(accountID: account.id, tokens: tokens)
        }
        let policy = settings(for: account).cachePolicy
        return CachedMailProvider(account: account, base: base, policy: policy)
    }

    func setAccountSyncing(_ accountID: UUID, isSyncing: Bool) {
        if isSyncing {
            syncingAccountIDs.insert(accountID)
            accountSyncIssue.removeValue(forKey: accountID)
        } else {
            syncingAccountIDs.remove(accountID)
            accountSyncProgress.removeValue(forKey: accountID)
            accountSyncFraction.removeValue(forKey: accountID)
        }
        cacheRevision &+= 1
    }

    /// Progress arrives for every batch, and each published change redraws every view watching AppState, so
    /// updates go out at most every quarter second per mailbox (the latest one always lands).
    func setAccountSyncProgress(_ accountID: UUID, message: String?, fraction: Double? = nil) {
        guard let message, !message.isEmpty else {
            progressWindows.removeValue(forKey: accountID)
            applySyncProgress(accountID, message: nil, fraction: fraction)
            return
        }
        if progressWindows[accountID] != nil {
            progressWindows[accountID] = PendingProgress(message: message, fraction: fraction)
            return
        }
        applySyncProgress(accountID, message: message, fraction: fraction)
        progressWindows[accountID] = PendingProgress()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, let pending = progressWindows.removeValue(forKey: accountID), let latest = pending.message else { return }
            setAccountSyncProgress(accountID, message: latest, fraction: pending.fraction)
        }
    }

    private struct PendingProgress {
        var message: String?
        var fraction: Double?
    }

    private func applySyncProgress(_ accountID: UUID, message: String?, fraction: Double?) {
        if let message {
            if accountSyncProgress[accountID] != message { accountSyncProgress[accountID] = message }
        } else if accountSyncProgress[accountID] != nil {
            accountSyncProgress.removeValue(forKey: accountID)
        }
        if let fraction, accountSyncFraction[accountID] != fraction {
            accountSyncFraction[accountID] = fraction
        }
    }

    func setAccountSyncIssue(_ accountID: UUID, _ issue: String?) {
        if let issue, !issue.isEmpty {
            accountSyncIssue[accountID] = issue
        } else {
            accountSyncIssue.removeValue(forKey: accountID)
        }
        cacheRevision &+= 1
    }

    func syncProgressMessage(for account: MailAccount) -> String? {
        accountSyncProgress[account.id]
    }

    /// Share of the running pass done, once the pass can tell.
    func syncFraction(for account: MailAccount) -> Double? {
        accountSyncFraction[account.id]
    }

    /// Why the last pass stopped short, until the next one starts.
    func syncIssue(for account: MailAccount) -> String? {
        accountSyncIssue[account.id]
    }

    func isSyncingCache(for account: MailAccount) -> Bool {
        syncingAccountIDs.contains(account.id)
    }

    func pauseMailboxSync(account: MailAccount) {
        Task {
            await MailboxSyncCoordinator.shared.cancelSync(accountID: account.id)
        }
    }

    func updateAccountSync(accountID: UUID, _ change: (inout MailAccount) -> Void) {
        guard let store = try? storeOwning(accountID: accountID) else { return }
        try? store.mutate { payload in
            if let index = payload.accounts.firstIndex(where: { $0.id == accountID }) {
                change(&payload.accounts[index])
            }
        }
        applyUnlockedState(preserveStatus: true)
    }

    /// Applies one change to every mailbox in every unlocked vault, writing each vault once.
    func updateAllAccountsSync(_ change: (inout MailAccount) -> Void) {
        for store in stores.values where store.payload != nil {
            try? store.mutate { payload in
                for index in payload.accounts.indices {
                    change(&payload.accounts[index])
                }
            }
        }
        applyUnlockedState(preserveStatus: true)
    }

    func openSettings(_ pane: SettingsPane) {
        pendingSettingsPane = pane
        pendingSettingsOpen = true
    }

    func openAccount(_ accountID: UUID) {
        pendingAccountID = accountID
    }

    func openPendingSends() {
        pendingPendingSendsOpen = true
    }

    // MARK: - Message links

    /// Opens a `mailmcp://message` link in a standalone viewer window when unlocked, or queues it until unlock.
    /// Returns false for other URLs (such as OAuth callbacks).
    func handleMessageURL(_ url: URL) -> Bool {
        guard MessageLink.isMessageURL(url) else { return false }
        guard let link = MessageLink(url: url) else {
            errorMessage = "This MailMCP link is incomplete. It needs an account and a message id."
            return true
        }
        if isUnlocked, let openStandalone = standaloneMessageOpener {
            openStandalone(link)
        } else {
            pendingMessageLink = link
        }
        return true
    }

    /// Opens any queued `mailmcp://message` link in a standalone viewer window once unlocked.
    func openPendingMessageLink() {
        guard isUnlocked, let link = pendingMessageLink, let openStandalone = standaloneMessageOpener else { return }
        pendingMessageLink = nil
        openStandalone(link)
    }

    func linkFolder(message: MailMessage?, messageID: String, account: MailAccount) -> String {
        let folders = mailFolders(for: account).filter(\.selectable)
        let inbox = folders.first { MailboxMatcher.kind(ofName: $0.name) == .inbox }?.name ?? "INBOX"
        guard let candidate = message?.mailbox ?? MessageLocator.parse(messageID).imapFolder, !candidate.isEmpty else {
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
        return inbox
    }

    // MARK: - Auto-sync scheduler

    private var allUnlockedAccounts: [MailAccount] {
        stores.values.compactMap(\.payload).flatMap(\.accounts)
    }

    func nextAutoSyncDate(for account: MailAccount) -> Date? {
        nextAutoSyncDate(for: account, lastSyncedAt: MailboxCacheStore.shared.accountWatermark(accountID: account.id).lastSyncedAt)
    }

    func nextAutoSyncDate(for account: MailAccount, lastSyncedAt: Date?) -> Date? {
        guard let interval = account.syncSchedule.interval else { return nil }
        guard let lastSyncedAt else { return Date() }
        return lastSyncedAt.addingTimeInterval(interval)
    }

    private func startAutoSyncScheduler() {
        guard autoSyncTask == nil else { return }
        autoSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            while !Task.isCancelled {
                await self?.runAutoSyncTick()
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    private func stopAutoSyncScheduler() {
        autoSyncTask?.cancel()
        autoSyncTask = nil
        autoSyncPausedReason = nil
    }

    /// Starts at most one due mailbox per tick so mailboxes don't all hit the network at once.
    private func runAutoSyncTick() async {
        guard isUnlocked else { return }
        let scheduled = allUnlockedAccounts.filter { $0.syncSchedule != .manual }
        guard !scheduled.isEmpty else {
            autoSyncPausedReason = nil
            return
        }
        let wantsPowerCheck = scheduled.contains { settings(for: $0).cachePolicy.pauseAutoSyncOnBattery }
        let deferReason = wantsPowerCheck ? PowerState.deferReason() : nil
        if autoSyncPausedReason != deferReason {
            autoSyncPausedReason = deferReason
        }
        let now = Date()
        let scheduledIDs = scheduled.map(\.id)
        let lastSyncedMap: [UUID: Date] = await Task.detached(priority: .utility) {
            var map: [UUID: Date] = [:]
            for id in scheduledIDs {
                if let syncedAt = MailboxCacheStore.shared.accountWatermark(accountID: id).lastSyncedAt {
                    map[id] = syncedAt
                }
            }
            return map
        }.value
        guard isUnlocked else { return }
        for account in scheduled {
            let policy = settings(for: account).cachePolicy
            if deferReason != nil && policy.pauseAutoSyncOnBattery { continue }
            guard let due = nextAutoSyncDate(for: account, lastSyncedAt: lastSyncedMap[account.id]), due <= now,
                  !syncingAccountIDs.contains(account.id),
                  await !MailboxSyncCoordinator.shared.isSyncing(accountID: account.id),
                  let base = try? MailProviderFactory.make(account: account, onTokens: { [weak self] tokens in
                      self?.updateTokens(accountID: account.id, tokens: tokens)
                  }) else { continue }
            Task {
                await MailboxSyncCoordinator.shared.scheduledSync(
                    account: account,
                    provider: base,
                    policy: policy,
                    store: .shared
                )
            }
            break
        }
    }

    // MARK: - Mailbox cache

    /// The sidebar and Sync rows ask for every mailbox on each render, which during a sync is several times a
    /// second. Only an account's first call queries on the main thread; after a cache change the last numbers
    /// are served while one background pass refreshes every account.
    func cacheStats(for account: MailAccount) -> AccountCacheStats {
        if statsMemoRevision != cacheRevision {
            statsMemoRevision = cacheRevision
            scheduleStatsRefresh()
        }
        if let stats = statsMemo[account.id] { return stats }
        let stats = MailboxCacheStore.shared.accountStats(accountID: account.id)
        statsMemo[account.id] = stats
        return stats
    }

    private func scheduleStatsRefresh() {
        guard statsRefresh == nil else {
            statsRefreshAgain = true
            return
        }
        statsRefresh = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            let ids = allUnlockedAccounts.map(\.id)
            let fresh = await Task.detached(priority: .utility) {
                MailboxCacheStore.shared.accountStats(accountIDs: ids)
            }.value
            let changed = fresh.contains { statsMemo[$0.key] != $0.value }
            statsMemo.merge(fresh) { _, new in new }
            statsRefresh = nil
            if changed {
                statsGeneration &+= 1
            }
            if statsRefreshAgain {
                statsRefreshAgain = false
                scheduleStatsRefresh()
            }
        }
    }

    /// Views ask for folders on every redraw, so the cached list is read once per cache revision.
    func mailFolders(for account: MailAccount) -> [MailFolderCount] {
        let cached: [MailFolderCount]
        if let memo = cachedFolderLists[account.id], memo.revision == cacheRevision {
            cached = memo.folders
        } else {
            cached = MailboxCacheStore.shared.cachedFolders(accountID: account.id).map {
                MailFolderCount(name: $0.name, messages: $0.messages, unseen: $0.unseen, selectable: $0.selectable, remoteID: $0.remoteID)
            }
            cachedFolderLists[account.id] = (cacheRevision, cached)
        }
        guard let live = liveFolders[account.id] else { return cached }
        // The server's list never includes the local folder of kept copies.
        return live + cached.filter { $0.name == MailboxCacheStore.removedFolder }
    }

    func refreshFolders(for account: MailAccount, force: Bool = false) {
        if !force, let last = folderRefreshDates[account.id], Date().timeIntervalSince(last) < 120 { return }
        folderRefreshDates[account.id] = Date()
        guard let mail = try? provider(for: account) else { return }
        Task { [weak self] in
            guard let folders = try? await mail.listFolders(includeCounts: true), !folders.isEmpty else {
                self?.folderRefreshDates[account.id] = nil
                return
            }
            self?.liveFolders[account.id] = folders
        }
    }

    func adjustUnseen(accountID: UUID, folder: String, delta: Int) {
        MailboxCacheStore.shared.adjustFolderUnseen(accountID: accountID, folder: folder, delta: delta)
        guard var folders = liveFolders[accountID],
              let index = folders.firstIndex(where: { $0.name == folder }),
              let unseen = folders[index].unseen else { return }
        folders[index].unseen = max(unseen + delta, 0)
        liveFolders[accountID] = folders
    }

    func syncMailboxCacheNow(account: MailAccount) async {
        let policy = settings(for: account).cachePolicy
        let base: any MailProviding
        do {
            base = try MailProviderFactory.make(account: account, onTokens: { [weak self] tokens in
                self?.updateTokens(accountID: account.id, tokens: tokens)
            })
        } catch {
            setAccountSyncIssue(account.id, "Sync stopped: \(error.localizedDescription)")
            return
        }
        await MailboxSyncCoordinator.shared.syncNow(
            account: account,
            provider: base,
            policy: policy,
            store: .shared
        )
        cacheRevision &+= 1
    }

    func clearMailboxCache(account: MailAccount) {
        guard !isExportingMailbox(account.id) else { return }
        MailboxCacheStore.shared.clearAll(accountID: account.id)
        Task {
            await MailboxSyncCoordinator.shared.resetCooldown(accountID: account.id)
        }
        cacheRevision &+= 1
        statusMessage = "Cleared cache for \(account.email)."
    }

    // MARK: - Mailbox Export

    func exportStatus(for account: MailAccount) -> MailboxExportStatus {
        exportStatusByAccount[account.id] ?? .idle
    }

    func isExportingMailbox(_ accountID: UUID) -> Bool {
        exportStatusByAccount[accountID]?.isRunning == true
    }

    func exportSnapshot(for account: MailAccount) -> MailboxExportSnapshot {
        _ = cacheRevision
        let effective = settings(for: account).cachePolicy.effective(for: account)
        return MailboxCacheStore.shared.exportSnapshot(
            account: account,
            syncOptionTitle: effective.scope.title,
            isSyncing: isSyncingCache(for: account),
            syncProgressText: syncProgressMessage(for: account)
        )
    }

    func startMailboxExport(
        account: MailAccount,
        options: MailboxExportOptions,
        destinationURL: URL,
        syncFirst: Bool
    ) {
        let accountID = account.id
        cancelMailboxExport(accountID: accountID)

        let effective = settings(for: account).cachePolicy.effective(for: account)
        let isGmail = account.provider == .gmail
            || account.imap?.imapHost.lowercased().contains("gmail") == true
            || account.imap?.imapHost.lowercased().contains("googlemail") == true

        exportStatusByAccount[accountID] = .exporting(
            progress: 0.01,
            stage: syncFirst ? "Syncing before export…" : "Exporting stored mail…",
            detail: syncFirst ? "Updating local cache from server…" : "Preparing export…"
        )

        exportTasks[accountID] = Task { [weak self] in
            guard let self else { return }

            if syncFirst {
                let wasAlreadySyncing = self.syncingAccountIDs.contains(accountID)
                if wasAlreadySyncing {
                    while self.syncingAccountIDs.contains(accountID) {
                        if Task.isCancelled {
                            self.exportStatusByAccount[accountID] = .idle
                            self.exportTasks.removeValue(forKey: accountID)
                            return
                        }
                        let detail = self.syncProgressMessage(for: account) ?? "Waiting for active sync to finish…"
                        self.exportStatusByAccount[accountID] = .exporting(
                            progress: 0.05,
                            stage: "Syncing before export…",
                            detail: detail
                        )
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                } else {
                    let syncRunner = Task {
                        await self.syncMailboxCacheNow(account: account)
                    }
                    let progressMonitor = Task {
                        while !syncRunner.isCancelled && self.syncingAccountIDs.contains(accountID) {
                            let detail = self.syncProgressMessage(for: account) ?? "Syncing mailbox…"
                            self.exportStatusByAccount[accountID] = .exporting(
                                progress: 0.06,
                                stage: "Syncing before export…",
                                detail: detail
                            )
                            try? await Task.sleep(for: .milliseconds(250))
                        }
                    }
                    await syncRunner.value
                    progressMonitor.cancel()
                }

                if Task.isCancelled {
                    self.exportStatusByAccount[accountID] = .idle
                    self.exportTasks.removeValue(forKey: accountID)
                    return
                }

                if let issue = self.syncIssue(for: account), !issue.isEmpty {
                    self.exportStatusByAccount[accountID] = .failed(
                        "Sync failed before export: \(issue). You can use Export… to export locally cached mail offline."
                    )
                    self.exportTasks.removeValue(forKey: accountID)
                    return
                }
            }

            let freshStats = MailboxCacheStore.shared.accountStats(accountID: accountID)
            let metadata = MailboxExportMetadata(
                accountID: accountID,
                accountEmail: account.email,
                providerTitle: account.provider.title,
                isGmail: isGmail,
                syncOptionTitle: effective.scope.title,
                exportedAt: Date(),
                lastSyncedAt: freshStats.lastSyncedAt
            )

            let exporter = MailboxExporter(source: MailboxCacheStore.shared)
            let worker = Task.detached(priority: .utility) { () throws -> MailboxExportResult in
                try exporter.export(
                    metadata: metadata,
                    options: options,
                    destinationURL: destinationURL
                ) { fraction, stage, detail in
                    Task { @MainActor [weak self] in
                        guard let self, self.exportTasks[accountID] != nil else { return }
                        self.exportStatusByAccount[accountID] = .exporting(
                            progress: fraction,
                            stage: stage,
                            detail: detail
                        )
                    }
                }
            }

            do {
                let result = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled else {
                    self.exportStatusByAccount[accountID] = .idle
                    self.exportTasks.removeValue(forKey: accountID)
                    return
                }
                self.exportStatusByAccount[accountID] = .completed(
                    outputURL: result.outputURL,
                    exportedCount: result.exportedCount,
                    totalBytes: result.totalBytes,
                    includedSummary: result.includedSummary
                )
            } catch MailboxExportError.cancelled {
                self.exportStatusByAccount[accountID] = .idle
            } catch is CancellationError {
                self.exportStatusByAccount[accountID] = .idle
            } catch {
                self.exportStatusByAccount[accountID] = .failed(error.localizedDescription)
            }
            self.exportTasks.removeValue(forKey: accountID)
        }
    }

    func cancelMailboxExport(accountID: UUID) {
        exportTasks[accountID]?.cancel()
        exportTasks.removeValue(forKey: accountID)
        if exportStatusByAccount[accountID]?.isRunning == true {
            exportStatusByAccount[accountID] = .idle
        }
    }

    private func cancelAllExports() {
        for task in exportTasks.values { task.cancel() }
        exportTasks.removeAll()
        exportStatusByAccount.removeAll()
    }

    /// Queues every unlocked mailbox that is neither syncing nor queued, and runs the queue a few at a time.
    /// Returns how many were added; safe to call while earlier ones are still running.
    @discardableResult
    func syncAllIdleMailboxes() -> Int {
        queueMailboxSync(allUnlockedAccounts).values.filter { $0 == .queued }.count
    }

    enum SyncRequestOutcome: String, Sendable {
        case queued
        case alreadySyncing = "already_syncing"
        case alreadyQueued = "already_queued"
    }

    /// Adds the mailboxes to the Sync All queue, skipping any already syncing or queued.
    @discardableResult
    func queueMailboxSync(_ accounts: [MailAccount]) -> [UUID: SyncRequestOutcome] {
        var outcomes: [UUID: SyncRequestOutcome] = [:]
        for account in accounts where outcomes[account.id] == nil {
            if syncingAccountIDs.contains(account.id) {
                outcomes[account.id] = .alreadySyncing
            } else if queuedSyncAccountIDs.contains(account.id) {
                outcomes[account.id] = .alreadyQueued
            } else {
                outcomes[account.id] = .queued
                syncQueue.append(account.id)
                queuedSyncAccountIDs.insert(account.id)
            }
        }
        while syncWorkers < Self.syncAllConcurrency, !syncQueue.isEmpty {
            syncWorkers += 1
            Task { await runSyncQueue() }
        }
        return outcomes
    }

    /// Whether any of the mailboxes is syncing or waiting in the queue.
    func isSyncPending(_ accountIDs: [UUID]) -> Bool {
        accountIDs.contains { syncingAccountIDs.contains($0) || queuedSyncAccountIDs.contains($0) }
    }

    func isQueuedForSync(_ account: MailAccount) -> Bool {
        queuedSyncAccountIDs.contains(account.id)
    }

    private static let syncAllConcurrency = 4

    private func runSyncQueue() async {
        while !syncQueue.isEmpty {
            let id = syncQueue.removeFirst()
            queuedSyncAccountIDs.remove(id)
            guard !syncingAccountIDs.contains(id),
                  let account = allUnlockedAccounts.first(where: { $0.id == id }) else { continue }
            // Marked before the pass reports itself, so a caller waiting on queued-or-syncing sees no gap.
            syncingAccountIDs.insert(id)
            await syncMailboxCacheNow(account: account)
            if syncingAccountIDs.contains(id) {
                setAccountSyncing(id, isSyncing: false)
            }
        }
        syncWorkers -= 1
    }

    func deleteRemovedMail() {
        MailboxCacheStore.shared.deleteRemoved()
        cacheRevision &+= 1
    }

    /// Drops one attachment's bytes from its stored message; returns the bytes freed.
    @discardableResult
    func removeStoredAttachment(_ attachment: CachedAttachmentRecord) async -> Int64 {
        await Task.detached(priority: .userInitiated) {
            let store = MailboxCacheStore.shared
            guard let key = store.contentKey(accountID: attachment.accountID, id: attachment.messageID) else { return Int64(0) }
            return store.omitAttachments(accountID: attachment.accountID, contentKey: key, partIDs: [attachment.partID])
        }.value
    }

    /// Drops every stored attachment's bytes, keeping the messages' text; returns the bytes freed.
    @discardableResult
    func clearStoredAttachments() async -> Int64 {
        await Task.detached(priority: .userInitiated) {
            let store = MailboxCacheStore.shared
            var freed: Int64 = 0
            for item in store.contentsWithStoredAttachments() {
                freed += store.omitAttachments(accountID: item.accountID, contentKey: item.contentKey, partIDs: item.partIDs)
            }
            return freed
        }.value
    }

    func clearMailboxCache() {
        MailboxCacheStore.shared.clearAll()
        Task {
            await MailboxSyncCoordinator.shared.resetCooldown()
        }
        cacheRevision &+= 1
        statusMessage = "Mailbox cache cleared."
    }

    func resolveAccount(idOrEmail: String?) throws -> MailAccount {
        try ExposedAccountResolver.resolve(idOrEmail: idOrEmail, accounts: exposedAccounts())
    }

    func resolveAccounts(ids: [String]) throws -> [MailAccount] {
        let exposed = exposedAccounts()
        guard !exposed.isEmpty else { throw MailMCPError.accountNotFound }
        if ids.isEmpty { return exposed }
        var seen = Set<UUID>()
        var result: [MailAccount] = []
        for id in ids {
            let account = try ExposedAccountResolver.resolve(idOrEmail: id, accounts: exposed)
            if seen.insert(account.id).inserted {
                result.append(account)
            }
        }
        return result
    }

    func vaultName(for account: MailAccount) -> String {
        for summary in unlockedVaults where summary.accounts.contains(where: { $0.id == account.id }) {
            return summary.name
        }
        return activeName
    }

    func vaultID(for account: MailAccount) -> UUID? {
        for summary in unlockedVaults where summary.accounts.contains(where: { $0.id == account.id }) {
            return summary.id
        }
        return activeVaultID
    }

    func enqueueSend(_ pending: PendingSend) {
        pendingSends.append(pending)
        PendingSendStore.save(pendingSends)
    }

    func removePending(id: UUID) {
        pendingSends.removeAll { $0.id == id }
        PendingSendStore.save(pendingSends)
    }

    func confirmPendingSend(_ pending: PendingSend) async throws -> String {
        let account = try resolveAccount(idOrEmail: pending.accountID.uuidString)
        try assertSafety(.send, for: account)
        let mail = try provider(for: account)
        let result = try await mail.send(
            to: pending.to,
            cc: pending.cc,
            bcc: pending.bcc,
            subject: pending.subject,
            body: pending.body,
            extraHeaders: pending.extraHeaders
        )
        removePending(id: pending.id)
        return result
    }

    func assertSafety(_ required: SafetyMode, for account: MailAccount? = nil) throws {
        let mode: SafetyMode
        if let account, let store = try? storeOwning(accountID: account.id) {
            mode = store.payload?.settings.safetyMode ?? .readOnly
        } else {
            mode = activeStore?.payload?.settings.safetyMode ?? .readOnly
        }
        switch required {
        case .readOnly:
            return
        case .drafts:
            guard mode.allowsOrganize else {
                throw MailMCPError.safetyDenied("MailMCP is in read-only mode. Allow drafts/organize in Settings.")
            }
        case .send:
            guard mode.allowsSend else {
                throw MailMCPError.safetyDenied("Sending is disabled. Set safety mode to “Read + drafts + send” in Settings.")
            }
        }
    }

    func installCursorMCP() throws {
        try installMCP(for: .cursor)
    }

    func installMCP(for client: MCPClientKind) throws {
        let path = try MCPClientInstaller.install(client)
        lastMCPInstallPath = path
        statusMessage = "Installed MailMCP for \(client.title) → \(path)"
    }

    func setTool(_ name: String, enabled: Bool) throws {
        try setTools([name], enabled: enabled)
    }

    func setTools(_ names: [String], enabled: Bool) throws {
        try updateSettings { settings in
            var disabled = Set(settings.disabledTools)
            for name in names {
                if enabled {
                    disabled.remove(name)
                } else {
                    disabled.insert(name)
                }
            }
            settings.disabledTools = disabled.sorted()
        }
        ToolGateStore.save(settings.disabledTools)
    }

    private func unlockDescriptor(_ descriptor: VaultDescriptor, passphrase: String) throws {
        let store = stores[descriptor.id] ?? VaultStore(vaultURL: descriptor.localURL)
        try store.unlock(passphrase: passphrase, at: descriptor.localURL)
        try store.ensureIdentity(defaultID: descriptor.id, defaultName: descriptor.name)
        var updated = descriptor
        if let payload = store.payload {
            if payload.vaultID != descriptor.id {
                stores.removeValue(forKey: descriptor.id)
                registry.replaceID(descriptor.id, with: payload.vaultID)
                updated.id = payload.vaultID
            }
            updated.name = payload.name
            updated.localPath = store.vaultURL.path
            if updated.syncPath == nil {
                updated.syncPath = payload.settings.syncFolderPath
            }
        }
        stores[updated.id] = store
        registry.upsert(updated)
        registry.activeID = updated.id
        persistRegistry()
        applyUnlockedState()
    }

    private func presentMerge(store: VaultStore, incoming: VaultPayload, incomingURL: URL, isReplicaConflict: Bool) {
        guard let current = store.payload, let id = store.vaultID else { return }
        let preview = VaultMerge.preview(current: current, incoming: incoming)
        var choices: [String: MergeChoice] = [:]
        for conflict in preview.conflicts {
            choices[conflict.key] = .current
        }
        pendingMerge = VaultMergeSession(
            vaultID: id,
            incomingURL: incomingURL,
            incomingPayload: incoming,
            preview: preview,
            isReplicaConflict: isReplicaConflict,
            accountChoices: choices,
            settingsChoice: .current
        )
        if preview.isNoOp {
            statusMessage = "The incoming vault already matches this one."
        }
    }

    private func mutateActive(_ body: (inout VaultPayload) -> Void) throws {
        guard let store = activeStore else { throw MailMCPError.vaultLocked }
        try store.mutate(body)
        if let id = store.vaultID, var descriptor = registry.descriptor(id: id) {
            descriptor.name = store.payload?.name ?? descriptor.name
            registry.upsert(descriptor)
            persistRegistry()
        }
    }

    private func storeOwning(accountID: UUID) throws -> VaultStore {
        for store in stores.values {
            if store.payload?.accounts.contains(where: { $0.id == accountID }) == true {
                return store
            }
        }
        throw MailMCPError.accountNotFound
    }

    private func exposedAccounts() -> [MailAccount] {
        if showsAllUnlockedVaults {
            return unlockedVaults.flatMap(\.accounts)
        }
        return activeStore?.payload?.accounts ?? []
    }

    private func applyUnlockedState(preserveStatus: Bool = false) {
        guard let store = activeStore, store.isUnlocked else {
            isUnlocked = !stores.isEmpty
            publishAccounts()
            return
        }
        isUnlocked = true
        settings = store.payload?.settings ?? .default
        ToolGateStore.save(settings.disabledTools)
        vaultURL = store.vaultURL
        publishAccounts()
        if !preserveStatus {
            statusMessage = "Unlocked — \(accounts.count) account\(accounts.count == 1 ? "" : "s")"
        }
        startWatchers()
        consumePendingIMAPImportIfNeeded()
        startAutoSyncScheduler()
        syncVaultStateNow()
        preloadPromotionOrdersIfNeeded()
        startOrderIntelligenceScheduler()
    }

    private var isConsumingIMAPImport = false

    private func consumePendingIMAPImportIfNeeded() {
        guard !isConsumingIMAPImport, isUnlocked else { return }
        let marker = Paths.pendingIMAPImportURL
        guard let raw = try? String(contentsOf: marker, encoding: .utf8) else { return }
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        try? FileManager.default.removeItem(at: marker)
        guard !path.isEmpty else { return }
        isConsumingIMAPImport = true
        defer { isConsumingIMAPImport = false }
        _ = try? importIMAPAccounts(fromFile: URL(fileURLWithPath: path))
    }

    private func publishAccounts() {
        accounts = exposedAccounts()
    }

    private func persistRegistry() {
        try? VaultRegistryStore.save(registry)
    }

    private func startWatchers() {
        stopAllWatchers()
        for descriptor in registry.vaults {
            guard stores[descriptor.id]?.isUnlocked == true,
                  let replica = descriptor.replicaURL else { continue }
            let id = descriptor.id
            let watcher = VaultSyncWatcher(url: replica) { [weak self] in
                Task { @MainActor in
                    self?.handleExternalReload(vaultID: id)
                }
            }
            watcher.start()
            watchers[id] = watcher

            if let stateDir = descriptor.stateDirectoryURL {
                try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
                let marker = stateDir.appendingPathComponent("device-\(registry.deviceID).enc")
                let stateWatcher = VaultSyncWatcher(url: marker) { [weak self] in
                    Task { @MainActor in
                        self?.handleExternalStateChange(vaultID: id)
                    }
                }
                stateWatcher.start()
                stateWatchers[id] = stateWatcher
            }
        }
    }

    private func stopWatcher(_ id: UUID) {
        watchers[id]?.stop()
        watchers.removeValue(forKey: id)
        stateWatchers[id]?.stop()
        stateWatchers.removeValue(forKey: id)
    }

    private func stopAllWatchers() {
        for watcher in watchers.values {
            watcher.stop()
        }
        watchers.removeAll()
        for watcher in stateWatchers.values {
            watcher.stop()
        }
        stateWatchers.removeAll()
    }
}

enum PendingSendStore {
    static func load() -> [PendingSend] {
        guard let data = try? Data(contentsOf: Paths.pendingSendsURL) else { return [] }
        return (try? JSONCoders.decoder.decode([PendingSend].self, from: data)) ?? []
    }

    static func save(_ items: [PendingSend]) {
        try? JSONCoders.encoder.encode(items).write(to: Paths.pendingSendsURL, options: .atomic)
    }
}
