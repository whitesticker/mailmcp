import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsItem: Hashable {
    case addAccount
    case addVault
    case agents
    case history
    case pane(SettingsPane)
}

/// The settings list, shown in the window's middle column.
struct SettingsItemList: View {
    @Binding var item: SettingsItem

    var body: some View {
        VStack(spacing: 0) {
            List(selection: Binding(get: { item }, set: { if let value = $0 { item = value } })) {
                Section("Add") {
                    Label("Add an Account", systemImage: "envelope.badge.plus")
                        .tag(SettingsItem.addAccount)
                    Label("Add a Vault", systemImage: "externaldrive.badge.plus")
                        .tag(SettingsItem.addVault)
                    Label("Add to an Agent", systemImage: "puzzlepiece.extension")
                        .tag(SettingsItem.agents)
                }
                Section("Activity") {
                    Label("Tool History", systemImage: "clock.arrow.circlepath")
                        .tag(SettingsItem.history)
                }
                Section("Settings") {
                    ForEach(SettingsPane.allCases) { pane in
                        Label(pane.title, systemImage: pane.icon)
                            .tag(SettingsItem.pane(pane))
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

/// The selected settings item, shown in the window's detail column.
struct SettingsItemDetail: View {
    let item: SettingsItem

    var body: some View {
        switch item {
        case .addAccount:
            AddAccountView(inline: true)
        case .addVault:
            AddVaultView(inline: true)
        case .agents:
            AgentsView()
        case .history:
            ToolHistoryView()
        case .pane(let pane):
            SettingsView(pane: pane)
                .id(pane)
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    let pane: SettingsPane
    @State private var currentPassphrase = ""
    @State private var nextPassphrase = ""
    @State private var confirmPassphrase = ""
    @State private var localStatus: String?
    @State private var vaultName = ""
    @State private var mergePassphrase = ""
    @State private var showMergeImporter = false
    @State private var unlockTarget: UUID?
    @State private var unlockPassphrase = ""
    @State private var cacheStats = MailboxCacheStats()
    @State private var attachments: [CachedAttachmentRecord] = []
    @State private var storageReload: Task<Void, Never>?
    @State private var attachmentFilter: UUID?
    @State private var confirmClearCache = false
    @State private var confirmClearAttachments = false
    @State private var clearingAttachments = false
    @State private var confirmDeleteRemoved = false
    @State private var confirmRemoveVault = false

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch pane {
                case .safety:
                    safetyForm
                case .sync:
                    SyncSettingsView()
                case .intelligence:
                    OrderIntelligenceSettingsView(intelligence: appState.orderIntelligence)
                case .cache:
                    cacheForm
                case .oauth:
                    oauthForm
                case .vault:
                    vaultForm
                case .mcp:
                    mcpForm
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if let localStatus {
                Text(localStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
        .navigationTitle(pane.title)
        .onAppear {
            vaultName = appState.activeName
        }
        .onChange(of: appState.activeVaultID) { _, _ in
            vaultName = appState.activeName
        }
        .fileImporter(isPresented: $showMergeImporter, allowedContentTypes: [.item]) { result in
            handleImportedVault(result)
        }
    }

    private var safetyForm: some View {
        Form {
            Section("Agent Safety") {
                Picker("Agent safety", selection: safetyBinding) {
                    ForEach(SafetyMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Toggle("Confirm before send", isOn: confirmBinding)
                Text("Read-only blocks drafts, organize, and send. Confirm-before-send queues outbound mail until you approve it in MailMCP.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Startup") {
                Toggle("Launch MailMCP at login", isOn: launchAtLoginBinding)
                Text(LaunchAtLogin.statusSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var cacheForm: some View {
        let accounts = appState.unlockedVaults.flatMap(\.accounts)
        return Form {
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                    SettingsTile(
                        title: "On this Mac",
                        value: Self.bytes(cacheStats.sizeBytes),
                        detail: "messages + search index"
                    )
                    SettingsTile(title: "Messages", value: cacheStats.contentCount.formatted(), detail: "\(cacheStats.bodyCount.formatted()) with text")
                    SettingsTile(title: "Message files", value: Self.bytes(cacheStats.emlBytes), detail: ".eml, not in Spotlight")
                    SettingsTile(title: "Search index", value: Self.bytes(cacheStats.indexBytes))
                    SettingsTile(
                        title: "Last synced",
                        value: cacheStats.lastSyncAt?.formatted(date: .omitted, time: .shortened) ?? "Never",
                        detail: cacheStats.lastSyncAt?.formatted(date: .abbreviated, time: .omitted)
                    )
                }
                .padding(.vertical, 4)
            } header: {
                Text("Storage")
            } footer: {
                Text("Each message is one .eml file, stored once even when it is filed in several folders. Each mailbox’s sync option, in Settings › Sync, decides how much is kept; lowering it trims stored files after the next sync. Messages you open are always kept complete.")
            }

            Section {
                if accounts.count > 1 {
                    Picker("Mailbox", selection: $attachmentFilter) {
                        Text("All mailboxes").tag(UUID?.none)
                        ForEach(accounts) { account in
                            Text(account.email).tag(UUID?.some(account.id))
                        }
                    }
                }
                if attachments.isEmpty {
                    Text("No attachments indexed yet. Sizes appear once messages sync with text or everything, or when you open them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(attachments) { attachment in
                    LargestAttachmentRow(attachment: attachment, showsAccount: accounts.count > 1 && attachmentFilter == nil) { freed in
                        localStatus = freed > 0 ? "Removed \(attachment.filename) (\(Self.bytes(freed))) from this Mac." : "\(attachment.filename) wasn't stored on this Mac."
                        reloadStorage()
                    }
                }
            } header: {
                Text("Largest Attachments")
            } footer: {
                Text("The \(Self.attachmentLimit) largest attachments of mirrored messages. “On this Mac” ones take up space here; the rest stay on the server until opened. Drag one out to save it.")
            }

            Section {
                Toggle("Keep mail removed from the server", isOn: keepRemovedBinding)
                if cacheStats.removedCount > 0 {
                    LabeledContent("Kept copies") {
                        Text("\(cacheStats.removedCount.formatted()) messages · \(Self.bytes(cacheStats.removedBytes))")
                            .monospacedDigit()
                    }
                    Button("Delete Kept Copies…", role: .destructive) {
                        confirmDeleteRemoved = true
                    }
                }
            } header: {
                Text("Mail Removed from the Server")
            } footer: {
                Text("When a message is deleted on the server, or leaves every folder MailMCP syncs, its stored copy moves to a local “\(MailboxCacheStore.removedFolder)” folder instead of being deleted. A copy holds what was stored at that moment: only the headers under Headers only, unless you had opened the message. If the message shows up on the server again, it goes back to its folder.")
            }

            Section {
                HStack {
                    Button("Clear All Mail Storage…", role: .destructive) {
                        confirmClearCache = true
                    }
                    .disabled(cacheStats.contentCount == cacheStats.removedCount && cacheStats.messageCount == cacheStats.removedCount)
                    Button(clearingAttachments ? "Clearing Attachments…" : "Clear All Attachments…", role: .destructive) {
                        confirmClearAttachments = true
                    }
                    .disabled(clearingAttachments || cacheStats.storedAttachmentBytes == 0)
                }
            } footer: {
                Text("Clear All Mail Storage deletes every stored message and the search index from this Mac; the next sync downloads them again. Clear All Attachments removes only attachment files and keeps the mail text; an attachment downloads again when you open it. Both leave mail on the server and kept copies of removed mail alone.")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Clear all attachments?", isPresented: $confirmClearAttachments, titleVisibility: .visible) {
            Button("Remove \(Self.bytes(cacheStats.storedAttachmentBytes)) of Attachments", role: .destructive) {
                clearingAttachments = true
                Task {
                    let freed = await appState.clearStoredAttachments()
                    clearingAttachments = false
                    localStatus = "Removed \(Self.bytes(freed)) of attachments from this Mac."
                    reloadStorage()
                }
            }
        } message: {
            Text("Mail text stays on this Mac, and attachments stay on the server. Sync won't download them again; opening one does.")
        }
        .confirmationDialog("Clear all mail storage?", isPresented: $confirmClearCache, titleVisibility: .visible) {
            Button("Clear All", role: .destructive) {
                appState.clearMailboxCache()
                localStatus = "Mail storage cleared."
            }
        } message: {
            Text("Every mailbox syncs again from the server.")
        }
        .confirmationDialog("Delete kept copies of removed mail?", isPresented: $confirmDeleteRemoved, titleVisibility: .visible) {
            Button("Delete \(cacheStats.removedCount.formatted()) Messages", role: .destructive) {
                appState.deleteRemovedMail()
                localStatus = "Kept copies deleted."
            }
        } message: {
            Text("The server no longer has these messages, so they can't be downloaded again.")
        }
        .onAppear { reloadStorage() }
        .onDisappear { storageReload?.cancel() }
        .onChange(of: appState.cacheRevision) { _, _ in reloadStorage(after: .seconds(2)) }
        .onChange(of: attachmentFilter) { _, _ in reloadStorage() }
    }

    private static let attachmentLimit = 100

    private var keepRemovedBinding: Binding<Bool> {
        Binding(
            get: { appState.settings.cachePolicy.keepRemovedMail },
            set: { value in try? appState.updateSettings { $0.cachePolicy.keepRemovedMail = value } }
        )
    }

    fileprivate static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    /// Runs off the main thread. A sync changes the cache every second, so a delayed reload already waiting covers
    /// later changes too.
    private func reloadStorage(after delay: Duration = .zero) {
        if delay > .zero, storageReload != nil { return }
        storageReload?.cancel()
        let filter = attachmentFilter
        storageReload = Task {
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            let (stats, rows) = await Task.detached(priority: .userInitiated) {
                (MailboxCacheStore.shared.stats(),
                 MailboxCacheStore.shared.largestAttachments(accountID: filter, limit: Self.attachmentLimit))
            }.value
            guard !Task.isCancelled else { return }
            storageReload = nil
            guard filter == attachmentFilter else { return }
            cacheStats = stats
            if rows != attachments { attachments = rows }
        }
    }


    private var oauthForm: some View {
        Form {
            TextField("Google OAuth client ID", text: googleBinding)
            SecureField("Google OAuth client secret", text: googleSecretBinding)
            TextField("Microsoft Azure client ID", text: microsoftBinding)
        }
        .formStyle(.grouped)
    }

    private var vaultForm: some View {
        Form {
            Section {
                ForEach(appState.registry.vaults) { vault in
                    vaultRow(vault)
                }
                if let unlockTarget {
                    HStack(spacing: 8) {
                        SecureField(
                            "Passphrase for \(appState.registry.descriptor(id: unlockTarget)?.name ?? "vault")",
                            text: $unlockPassphrase
                        )
                        .onSubmit { unlockVault(unlockTarget) }
                        Button("Unlock") { unlockVault(unlockTarget) }
                            .keyboardShortcut(.defaultAction)
                        Button("Cancel") {
                            self.unlockTarget = nil
                            unlockPassphrase = ""
                        }
                    }
                }
            } header: {
                Text("Vaults")
            } footer: {
                Text("Mailboxes and settings come from the active vault. Unlock another to copy mailboxes between them or make it active.")
            }

            Section {
                vaultAction("Name", detail: "Shown in the vault list above.") {
                    TextField("Name", text: $vaultName)
                        .labelsHidden()
                        .frame(maxWidth: 180)
                        .onSubmit { renameVault() }
                    Button("Rename") { renameVault() }
                        .disabled(vaultName.trimmingCharacters(in: .whitespaces).isEmpty || vaultName == appState.activeName)
                }
                vaultAction("Backup copy", detail: "An encrypted .vault file to back up or open on another Mac.") {
                    Button("Export…") { exportVault() }
                }
                vaultAction("App passwords", detail: "IMAP sign-ins as a plain-text file. Export asks for Touch ID first.") {
                    Button("Import…") { importAppPasswords() }
                        .help("Add IMAP mailboxes from an exported file, or any text file of email and app password pairs")
                    Button("Export…") {
                        Task { await exportAppPasswords() }
                    }
                    .disabled(appState.appPasswordAccounts.isEmpty)
                    .help(appState.appPasswordAccounts.isEmpty ? "No mailbox in this vault signs in with an app password" : "Save every IMAP mailbox’s app password to a text file MailMCP can import")
                }
                vaultAction("Lock", detail: "Forgets the key until you unlock with your passphrase or Touch ID.") {
                    Button("Lock") {
                        if let id = appState.activeVaultID {
                            appState.lockVault(id)
                        }
                    }
                    Button("Lock All") { appState.lock() }
                }
                vaultAction("Remove from this Mac", detail: "Stops listing the vault here. The file stays where it is.") {
                    Button("Remove…", role: .destructive) { confirmRemoveVault = true }
                }
            } header: {
                Text("Active Vault · \(appState.activeName)")
            }

            Section {
                LabeledContent("Local file") {
                    Text(appState.vaultURL.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Cloud app folder") {
                    Text(appState.cloudSyncRootURL.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Vault sync folder") {
                    Text(appState.registry.active?.syncPath ?? appState.settings.syncFolderPath ?? "Not set")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Last sync", value: lastSyncLabel)
                if !appState.lastStateSyncSummary.isEmpty {
                    LabeledContent("Orders & Tags state", value: appState.lastStateSyncSummary)
                }
                FlowLayout {
                    Button("Use iCloud Drive/\(Paths.sanitizedFolderName(appState.activeName))") {
                        enableDefaultICloudSync()
                    }
                    Button("Choose vault folder…") { pickSyncFolder() }
                    Button("Change app root…") { pickCloudRootFolder() }
                    if appState.registry.cloudSyncRootPath != nil {
                        Button("Reset root") {
                            appState.setCloudSyncRoot(nil)
                            localStatus = appState.statusMessage
                        }
                    }
                    Button("Sync now") { syncNow() }
                }
            } header: {
                Text("Sync")
            } footer: {
                Text("By default, MailMCP keeps one subfolder per vault under iCloud Drive/MailMCP/ (Obsidian style), storing both the encrypted MailMCP.vault and encrypted per-device state (Orders AI cache, manual order overrides, and local tags) in state/device-*.enc with automatic conflict-free merging.")
            }

            Section {
                SecureField("Other vault’s passphrase", text: $mergePassphrase)
                FlowLayout {
                    Button("Merge vault…") { showMergeImporter = true }
                }
            } header: {
                Text("Merge")
            } footer: {
                Text("Opens another .vault, shows additions and conflicts, then writes your choices into this vault. The other file is not changed.")
            }

            Section {
                LabeledContent("Generation", value: String(appState.activeStore?.payload?.generation ?? 0))
                SecureField("Current passphrase", text: $currentPassphrase)
                SecureField("New passphrase", text: $nextPassphrase)
                SecureField("Confirm new passphrase", text: $confirmPassphrase)
                FlowLayout {
                    Button("Change passphrase") { changePassphrase() }
                }
            } header: {
                Text("Passphrase")
            } footer: {
                Text("Change passphrase re-encrypts this vault. You type this passphrase to unlock MailMCP; agents do not unlock it.")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Remove \(appState.activeName) from this Mac?", isPresented: $confirmRemoveVault, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let id = appState.activeVaultID {
                    appState.removeVaultReference(id)
                }
            }
        } message: {
            Text("The vault file isn’t deleted. You can add it back with its passphrase.")
        }
    }

    /// One vault action: what it does on the left, its buttons on the right.
    private func vaultAction<Controls: View>(_ title: String, detail: String, @ViewBuilder controls: () -> Controls) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            controls()
        }
    }

    @ViewBuilder
    private func vaultRow(_ vault: VaultDescriptor) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(vault.name)
                Text(vaultStatus(vault))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(vault.displayPath)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            if vault.id != appState.activeVaultID, appState.unlockedVaults.contains(where: { $0.id == vault.id }) {
                Button("Make active") {
                    try? appState.switchActiveVault(vault.id)
                    localStatus = appState.statusMessage
                }
            } else if vault.id != appState.activeVaultID {
                Button("Unlock…") { unlockTarget = vault.id }
            }
        }
    }

    private func vaultStatus(_ vault: VaultDescriptor) -> String {
        let unlocked = appState.unlockedVaults.contains(where: { $0.id == vault.id })
        if vault.id == appState.activeVaultID {
            return unlocked ? "Active" : "Active, locked"
        }
        return unlocked ? "Unlocked" : "Locked"
    }

    private var mcpForm: some View {
        Form {
            MCPAgentConnectionSection(isUnlocked: appState.isUnlocked)
            Section("Menu Bar & Dock") {
                Toggle("Command-Q keeps MailMCP in the menu bar", isOn: keepRunningBinding)
                Text("On by default so Command-Q does not kill agents. Use Quit in the menu bar icon to shut MailMCP down.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Hide Dock icon when window is closed", isOn: hideDockIconBinding)
                Text("Keeps the Dock icon and app menu while the MailMCP window is open, then hides the Dock icon once you close the window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Agent visibility") {
                Picker("Mailboxes agents can use", selection: mcpExposureBinding) {
                    ForEach(MCPExposure.allCases) { value in
                        Text(value.title).tag(value)
                    }
                }
                Text("Active vault only limits agents to the selected vault. All unlocked vaults includes every vault you have unlocked this session. Duplicate emails then require the account UUID.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(MCPToolCatalog.groups, id: \.title) { group in
                Section {
                    Text(group.intro)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle(groupEnabled(group.tools) ? "All enabled" : "All disabled", isOn: groupBinding(group.tools))
                    ForEach(group.tools) { tool in
                        toolToggle(tool)
                            .padding(.leading, 8)
                    }
                } header: {
                    Text(group.title)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func groupEnabled(_ tools: [MCPToolInfo]) -> Bool {
        tools.allSatisfy { !appState.settings.disabledTools.contains($0.name) }
    }

    private func groupBinding(_ tools: [MCPToolInfo]) -> Binding<Bool> {
        Binding(
            get: { groupEnabled(tools) },
            set: { enabled in try? appState.setTools(tools.map(\.name), enabled: enabled) }
        )
    }

    private func toolToggle(_ tool: MCPToolInfo) -> some View {
        Toggle(isOn: Binding(
            get: { !appState.settings.disabledTools.contains(tool.name) },
            set: { enabled in try? appState.setTool(tool.name, enabled: enabled) }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(tool.title)
                Text(tool.intro)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityLabel(tool.title)
        .accessibilityHint(tool.intro)
    }

    private var safetyBinding: Binding<SafetyMode> {
        Binding(
            get: { appState.settings.safetyMode },
            set: { value in try? appState.updateSettings { $0.safetyMode = value } }
        )
    }

    private var confirmBinding: Binding<Bool> {
        Binding(
            get: { appState.settings.confirmBeforeSend },
            set: { value in try? appState.updateSettings { $0.confirmBeforeSend = value } }
        )
    }

    private var googleBinding: Binding<String> {
        Binding(
            get: { appState.settings.googleClientID },
            set: { value in try? appState.updateSettings { $0.googleClientID = value } }
        )
    }

    private var googleSecretBinding: Binding<String> {
        Binding(
            get: { appState.settings.googleClientSecret },
            set: { value in try? appState.updateSettings { $0.googleClientSecret = value } }
        )
    }

    private var microsoftBinding: Binding<String> {
        Binding(
            get: { appState.settings.microsoftClientID },
            set: { value in try? appState.updateSettings { $0.microsoftClientID = value } }
        )
    }

    private var mcpExposureBinding: Binding<MCPExposure> {
        Binding(
            get: { appState.mcpExposure },
            set: { appState.setMCPExposure($0) }
        )
    }

    private var keepRunningBinding: Binding<Bool> {
        Binding(
            get: { appState.keepRunningOnCommandQ },
            set: { appState.keepRunningOnCommandQ = $0 }
        )
    }

    private var hideDockIconBinding: Binding<Bool> {
        Binding(
            get: { appState.hideDockIconWhenClosed },
            set: { appState.hideDockIconWhenClosed = $0 }
        )
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { LaunchAtLogin.isEnabled },
            set: { newValue in
                do {
                    try appState.setLaunchAtLogin(newValue)
                    localStatus = appState.statusMessage
                } catch {
                    localStatus = error.localizedDescription
                }
            }
        )
    }

    private func enableDefaultICloudSync() {
        do {
            try appState.enableDefaultICloudSync()
            localStatus = appState.statusMessage
        } catch {
            localStatus = error.localizedDescription
        }
    }

    private func pickCloudRootFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use as Sync Root"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        appState.setCloudSyncRoot(url)
        localStatus = appState.statusMessage
    }

    private var lastSyncLabel: String {
        let descriptor = appState.registry.active
        let status = descriptor?.lastSyncStatus.isEmpty == false ? descriptor?.lastSyncStatus : appState.lastSyncStatus
        if let at = descriptor?.lastSyncAt {
            return "\(at.formatted(date: .abbreviated, time: .shortened)) — \(status ?? "")"
        }
        return status?.isEmpty == false ? status! : "Not synced yet"
    }

    private func renameVault() {
        do {
            try appState.renameActiveVault(vaultName)
            localStatus = appState.statusMessage
        } catch {
            localStatus = error.localizedDescription
        }
    }

    private func unlockVault(_ id: UUID) {
        do {
            try appState.unlock(passphrase: unlockPassphrase, vaultID: id)
            unlockPassphrase = ""
            unlockTarget = nil
            localStatus = appState.statusMessage
        } catch {
            localStatus = error.localizedDescription
        }
    }

    private func handleImportedVault(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                try appState.prepareMerge(from: url, passphrase: mergePassphrase)
                localStatus = "Review the merge preview."
            } catch {
                localStatus = error.localizedDescription
            }
        case .failure(let error):
            localStatus = error.localizedDescription
        }
    }

    private func syncNow() {
        do {
            _ = try appState.syncNow()
            localStatus = appState.statusMessage
        } catch {
            localStatus = error.localizedDescription
        }
    }

    private func exportVault() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "MailMCP.vault"
        panel.allowedContentTypes = [.data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try appState.exportVault(to: url)
            localStatus = "Exported to \(url.path)"
        } catch {
            localStatus = error.localizedDescription
        }
    }

    private func exportAppPasswords() async {
        let count = appState.appPasswordAccounts.count
        guard await KeychainWrap.confirmOwner(reason: "export \(count) app password\(count == 1 ? "" : "s") from \(appState.activeName)") else {
            localStatus = "App passwords not exported."
            return
        }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "MailMCP app passwords.txt"
        panel.allowedContentTypes = [.plainText]
        panel.message = "The file is not encrypted. Keep it private and delete it once you’ve imported it."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let written = try appState.exportAppPasswords(to: url)
            localStatus = "Exported \(written) app password\(written == 1 ? "" : "s") to \(url.path). Delete the file once you’ve imported it."
        } catch {
            localStatus = error.localizedDescription
        }
    }

    private func importAppPasswords() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a file of email and app password pairs. Mailboxes already in \(appState.activeName) are skipped."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let result = try appState.importIMAPAccounts(fromFile: url)
            var parts = ["Added \(result.added.count) mailbox\(result.added.count == 1 ? "" : "es")"]
            if !result.skipped.isEmpty { parts.append("skipped \(result.skipped.count) already here") }
            if !result.errors.isEmpty { parts.append("\(result.errors.count) failed: \(result.errors.joined(separator: "; "))") }
            localStatus = parts.joined(separator: ", ") + "."
        } catch {
            localStatus = error.localizedDescription
        }
    }

    private func pickSyncFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try appState.setSyncFolder(url)
            localStatus = appState.statusMessage
        } catch {
            localStatus = error.localizedDescription
        }
    }

    private func changePassphrase() {
        guard nextPassphrase.count >= 8, nextPassphrase == confirmPassphrase else {
            localStatus = "New passphrase must match and be at least 8 characters."
            return
        }
        do {
            try appState.changePassphrase(current: currentPassphrase, next: nextPassphrase)
            currentPassphrase = ""
            nextPassphrase = ""
            confirmPassphrase = ""
            localStatus = "Passphrase updated."
        } catch {
            localStatus = error.localizedDescription
        }
    }
}

struct AgentsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var localStatus: String?
    @State private var copied = false
    @State private var expanded: Set<String> = []
    @State private var tick = 0

    private var snippet: String { MCPClientInstaller.snippet() }

    var body: some View {
        Form {
            Section {
                Text("Each agent launches a small helper that connects to this running MailMCP app. Unlock MailMCP first, then add the agent. If the window works but the agent does not, restart MailMCP in the agent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Agents") {
                ForEach(MCPClientKind.allCases) { client in
                    agentRow(client)
                }
            }
            Section("Config") {
                TextEditor(text: .constant(snippet))
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 160)
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(snippet, forType: .string)
                    copied = true
                }
                if let localStatus {
                    Text(localStatus).font(.caption)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Add to an Agent")
    }

    private func agentRow(_ client: MCPClientKind) -> some View {
        let state = MCPClientInstaller.state(for: client)
        _ = tick
        return DisclosureGroup(isExpanded: expandedBinding(client.id)) {
            VStack(alignment: .leading, spacing: 4) {
                Text(client.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(state.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        } label: {
            HStack(alignment: .center, spacing: 8) {
                Circle()
                    .fill(dotColor(state))
                    .frame(width: 8, height: 8)
                Text(client.title)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if state != .agentMissing {
                    Button(buttonTitle(for: client, state: state)) {
                        do {
                            try appState.installMCP(for: client)
                            localStatus = appState.statusMessage
                            tick += 1
                        } catch {
                            localStatus = error.localizedDescription
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private func expandedBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { isOn in
                if isOn {
                    expanded.insert(id)
                } else {
                    expanded.remove(id)
                }
            }
        )
    }

    private func dotColor(_ state: MCPInstallState) -> Color {
        switch state {
        case .added, .stale:
            return .green
        case .notAdded:
            return .yellow
        case .agentMissing:
            return .gray
        }
    }

    private func buttonTitle(for client: MCPClientKind, state: MCPInstallState) -> String {
        switch state {
        case .added: return "Update"
        case .stale: return "Fix path"
        case .notAdded: return "Add"
        case .agentMissing: return "Add"
        }
    }
}

/// Settings › Storage: one attachment in the largest-attachments list.
struct LargestAttachmentRow: View {
    @EnvironmentObject private var appState: AppState
    let attachment: CachedAttachmentRecord
    var showsAccount = false
    /// Called with the bytes freed after the attachment is removed from this Mac.
    var onRemove: (Int64) -> Void = { _ in }
    @State private var removing = false

    var body: some View {
        content
            .contentShape(Rectangle())
            .onDrag(dragItem)
            .contextMenu {
                Button("Show Email") { showEmail() }
                Button("Remove from This Mac") { remove() }
                    .disabled(!canRemove)
            }
    }

    private var canRemove: Bool {
        attachment.isStored && !attachment.isRemoved && !removing
    }

    private var content: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: attachment.isStored ? "internaldrive" : "icloud")
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .help(attachment.isStored ? "On this Mac" : "On the server only")
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.filename)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(SettingsView.bytes(attachment.size))
                .monospacedDigit()
                .foregroundStyle(attachment.isStored ? .primary : .secondary)
                .fixedSize()
            Button {
                remove()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(!canRemove)
            .opacity(attachment.isStored ? 1 : 0)
            .help(attachment.isRemoved
                  ? "This is a kept copy of mail removed from the server, so it can't be downloaded again"
                  : "Remove this attachment from this Mac. The email’s text stays, and opening the attachment downloads it again.")
            Button("Show") { showEmail() }
                .help("Open the email this attachment belongs to")
        }
    }

    private func showEmail() {
        _ = appState.handleMessageURL(MessageLink(accountID: attachment.accountID, messageID: attachment.messageID).url)
    }

    private func remove() {
        guard canRemove else { return }
        removing = true
        Task {
            let freed = await appState.removeStoredAttachment(attachment)
            removing = false
            onRemove(freed)
        }
    }

    private func dragItem() -> NSItemProvider {
        let attachment = attachment
        let appState = appState
        return AttachmentFiles.dragItem(filename: attachment.filename, mimeType: attachment.mimeType) {
            AttachmentFiles.storedCopy(
                accountID: attachment.accountID,
                messageID: attachment.messageID,
                attachmentID: attachment.partID,
                filename: attachment.filename
            )
        } later: {
            guard let account = appState.account(id: attachment.accountID) else {
                throw MailMCPError.invalidInput("This mailbox is no longer available.")
            }
            let url = try AttachmentFiles.newFolder(for: .open).appendingPathComponent(AttachmentFiles.safeFilename(attachment.filename))
            try await AttachmentFiles.write(
                attachment.partID,
                filename: attachment.filename,
                messageID: attachment.messageID,
                from: appState.provider(for: account),
                to: url
            )
            return url
        }
    }

    private var detail: String {
        var parts: [String] = []
        if !attachment.subject.isEmpty { parts.append(attachment.subject) }
        if !attachment.from.isEmpty { parts.append(attachment.from) }
        if let date = attachment.date { parts.append(date.formatted(date: .abbreviated, time: .omitted)) }
        if showsAccount, let account = appState.account(id: attachment.accountID) { parts.append(account.email) }
        return parts.joined(separator: " · ")
    }
}

/// Compact stat tile used in settings panels.
struct SettingsTile: View {
    let title: String
    let value: String
    var detail: String?
    var tint: Color?
    var progress: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(tint ?? .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let progress {
                ProgressView(value: progress)
                    .tint(tint ?? .accentColor)
                    .controlSize(.small)
            }
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Isolated subview so MCP connection/activity updates only redraw the MCP settings section.
private struct MCPAgentConnectionSection: View {
    let isUnlocked: Bool
    @EnvironmentObject private var mcpActivity: MCPActivityStore

    var body: some View {
        Section("Agent connection") {
            if mcpActivity.agents.isEmpty {
                LabeledContent("Status", value: mcpActivity.connectionSummary(isUnlocked: isUnlocked))
            } else {
                ForEach(mcpActivity.agents) { agent in
                    LabeledContent(agent.displayName) {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("Connected")
                            Text(agent.connectedAt.formatted(date: .omitted, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if !agent.version.isEmpty {
                                Text(agent.version)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
                if let lastMCPActivity = mcpActivity.lastActivity {
                    LabeledContent(
                        "Last tool call",
                        value: lastMCPActivity.formatted(date: .omitted, time: .shortened)
                    )
                }
            }
            if !isUnlocked {
                Text("Unlock the vault in this window to serve connected agents.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !mcpActivity.agents.isEmpty {
                Text("Agents are talking to this running app. Quit MailMCP from the menu bar to disconnect them. Unlock stays in memory until you lock, quit, or the app is restarted — there is no idle timeout.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Observes `OrderIntelligenceStatusModel` in isolation so 2-second CPU and backfill telemetry
/// only updates this settings pane when it is on screen.
private struct OrderIntelligenceSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var intelligence: OrderIntelligenceStatusModel

    var body: some View {
        let stats = intelligence.backfillStats
        let isPaused = appState.isOrderIntelligencePaused
        return Form {
            Section {
                Toggle("Use Apple Intelligence for order details", isOn: orderAIEnabledBinding)
                    .disabled(!appState.isOrderIntelligenceAvailable)
                LabeledContent("Availability") {
                    Text(appState.orderIntelligenceAvailability)
                        .font(.caption)
                        .foregroundStyle(appState.isOrderIntelligenceAvailable ? Color.secondary : Color.orange)
                }
            } header: {
                Text("On-Device Intelligence")
            } footer: {
                Text("Deterministic rules extract tracking URLs and numbers immediately. Apple Intelligence runs locally on this Mac to refine item summaries, amounts, and edge-case statuses. Results sync encrypted across devices.")
            }

            if appState.isOrderIntelligenceAvailable && appState.orderIntelligenceSettings.enabled {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if intelligence.statsLoading && stats.totalCandidates == 0 {
                                ProgressView().controlSize(.small)
                                Text("Counting order emails across all history…")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            } else if stats.totalCandidates == 0 {
                                Text("No order emails found yet")
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.secondary)
                            } else if stats.remainingCount == 0 {
                                Label("All caught up", systemImage: "checkmark.circle.fill")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.green)
                                Spacer()
                                Text("\(stats.analyzedCount.formatted()) / \(stats.totalCandidates.formatted()) analyzed")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("\(stats.remainingCount.formatted()) yet to run")
                                    .font(.callout.weight(.semibold))
                                Spacer()
                                Text("\(stats.analyzedCount.formatted()) / \(stats.totalCandidates.formatted()) analyzed")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if stats.totalCandidates > 0 {
                            ProgressView(value: Double(stats.analyzedCount), total: Double(stats.totalCandidates))
                                .progressViewStyle(.linear)
                                .tint(isPaused ? .orange : (stats.remainingCount == 0 ? .green : .accentColor))
                        }

                        HStack(spacing: 8) {
                            if intelligence.running {
                                ProgressView().controlSize(.mini)
                            }
                            Text(intelligence.status.isEmpty ? "Idle" : intelligence.status)
                                .font(.caption)
                                .foregroundStyle(isPaused ? .orange : .secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            if let cpu = intelligence.cpuPercent {
                                Text("CPU \(Int(cpu.rounded()))%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(cpu > appState.orderIntelligenceSettings.abortCPUThresholdPercent ? Color.orange : Color.secondary)
                            }
                        }

                        FlowLayout(spacing: 8) {
                            if isPaused {
                                Button("Resume Backfill") {
                                    appState.resumeOrderIntelligence()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            } else {
                                Button("Pause for 6 Hours") {
                                    appState.pauseOrderIntelligence(hours: 6)
                                }
                                .controlSize(.small)
                            }

                            Button("Run Now") {
                                if isPaused {
                                    appState.resumeOrderIntelligence()
                                }
                                appState.runOrderIntelligencePass(heavy: true, ignoreScheduleWindow: true)
                            }
                            .controlSize(.small)
                            .disabled(!appState.isUnlocked || intelligence.running || stats.remainingCount == 0)

                            Button {
                                appState.refreshOrderIntelligenceBackfillStats()
                            } label: {
                                Label("Recount", systemImage: "arrow.clockwise")
                            }
                            .controlSize(.small)
                            .disabled(!appState.isUnlocked || intelligence.statsLoading)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Backfill Progress")
                }

                Section {
                    Toggle("Analyze recent orders on open", isOn: analyzeOnOpenBinding)
                    Toggle("Automatic background backfill (all history)", isOn: backgroundBackfillBinding)
                } header: {
                    Text("Automation")
                } footer: {
                    Text("Backfill runs across all stored order history with no time limit while plugged in and either the screen is locked/asleep or system CPU stays below 25% for 1 minute. It stops immediately if CPU rises above 50%.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            appState.refreshOrderIntelligenceBackfillStats()
        }
    }

    private var orderAIEnabledBinding: Binding<Bool> {
        Binding(
            get: { appState.orderIntelligenceSettings.enabled },
            set: { newValue in
                var s = appState.orderIntelligenceSettings
                s.enabled = newValue
                appState.updateOrderIntelligenceSettings(s)
            }
        )
    }

    private var analyzeOnOpenBinding: Binding<Bool> {
        Binding(
            get: { appState.orderIntelligenceSettings.analyzeRecentOnOpen },
            set: { newValue in
                var s = appState.orderIntelligenceSettings
                s.analyzeRecentOnOpen = newValue
                appState.updateOrderIntelligenceSettings(s)
            }
        )
    }

    private var backgroundBackfillBinding: Binding<Bool> {
        Binding(
            get: { appState.orderIntelligenceSettings.backgroundBackfillEnabled },
            set: { newValue in
                var s = appState.orderIntelligenceSettings
                s.backgroundBackfillEnabled = newValue
                appState.updateOrderIntelligenceSettings(s)
            }
        )
    }
}
