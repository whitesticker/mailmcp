import AppKit
import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var mcpActivity: MCPActivityStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    private var accounts: [MailAccount] {
        appState.unlockedVaults.flatMap(\.accounts)
    }

    private var isAnyAccountSyncing: Bool {
        accounts.contains { appState.isSyncingCache(for: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection

            if appState.parkedInMenuBarNotice {
                parkedNotice
            }

            agentStatusCard

            if !appState.pendingSends.isEmpty {
                pendingSendsCard
            }

            if appState.isUnlocked {
                mailboxesSection
            }

            Divider()
                .padding(.horizontal, -12)

            footerActions
        }
        .padding(12)
        .frame(width: 320)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 8) {
            Image(systemName: appState.isUnlocked ? "envelope.open.fill" : "lock.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(appState.isUnlocked ? Color.accentColor : .orange)
                .frame(width: 24, height: 24)
                .background(
                    (appState.isUnlocked ? Color.accentColor : .orange).opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 1) {
                Text("MailMCP")
                    .font(.headline)
                HStack(spacing: 5) {
                    Circle()
                        .fill(appState.isUnlocked ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)
                    Text(vaultSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if appState.isUnlocked {
                Button {
                    appState.lock()
                } label: {
                    Label("Lock", systemImage: "lock")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Lock all vaults")
            } else {
                Button {
                    bringMainWindowToFront()
                } label: {
                    Label("Unlock", systemImage: "lock.open")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }

    private var vaultSubtitle: String {
        if !appState.isUnlocked {
            return "Vault locked"
        }
        let vaultCount = appState.unlockedVaults.count
        let mailCount = accounts.count
        let mailText = "\(mailCount) mailbox\(mailCount == 1 ? "" : "es")"
        if vaultCount > 1 {
            return "\(vaultCount) vaults · \(mailText)"
        }
        return "Unlocked · \(mailText)"
    }

    private var parkedNotice: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Command-Q closed the window. Quit below to disconnect agents.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    // MARK: - MCP Agent Card

    private var agentStatusCard: some View {
        Button {
            openSettingsPane(.mcp)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(agentIndicatorColor)
                        .frame(width: 7, height: 7)
                    Text(mcpActivity.connectionSummary(isUnlocked: appState.isUnlocked))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }

                if !connectedAgentNames.isEmpty {
                    Text(connectedAgentNames)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if let latest = mcpActivity.toolHistory.first {
                    HStack(spacing: 5) {
                        Image(systemName: latest.succeeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(latest.succeeded ? .green : .red)
                        Text(latest.tool)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(latest.date.formatted(.relative(presentation: .named)))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.primary.opacity(0.07), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(MenuBarCardButtonStyle())
        .help("Open MCP & Agent settings")
    }

    private var agentIndicatorColor: Color {
        if !appState.isUnlocked { return .orange }
        return mcpActivity.agentCount > 0 ? .green : .secondary.opacity(0.6)
    }

    private var connectedAgentNames: String {
        let names = mcpActivity.agents
            .map(\.displayName)
            .filter { !$0.isEmpty }
        guard !names.isEmpty else { return "" }
        var seen: Set<String> = []
        let unique = names.filter { seen.insert($0).inserted }
        return unique.joined(separator: ", ")
    }

    // MARK: - Pending Sends

    private var pendingSendsCard: some View {
        Button {
            appState.openPendingSends()
            bringMainWindowToFront()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "paperplane.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(appState.pendingSends.count) send\(appState.pendingSends.count == 1 ? "" : "s") waiting for confirmation")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("Click to review and approve")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.orange.opacity(0.32), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(MenuBarCardButtonStyle())
    }

    // MARK: - Mailboxes

    private var mailboxesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Mailboxes")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !accounts.isEmpty {
                    Button {
                        _ = appState.syncAllIdleMailboxes()
                    } label: {
                        HStack(spacing: 4) {
                            if isAnyAccountSyncing {
                                ProgressView().controlSize(.mini)
                                Text("Syncing")
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text("Sync Now")
                            }
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isAnyAccountSyncing)
                }
            }
            .padding(.horizontal, 2)

            if accounts.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "tray")
                        .foregroundStyle(.tertiary)
                    Text("No mailboxes yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Add…") {
                        bringMainWindowToFront()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(accounts) { account in
                            mailboxRow(account)
                        }
                    }
                }
                .frame(maxHeight: min(CGFloat(accounts.count) * 48 + 4, 220))
            }
        }
    }

    private func mailboxRow(_ account: MailAccount) -> some View {
        let status = MailboxStatus(account: account, appState: appState)
        let fraction = appState.syncFraction(for: account)
        let unread = inboxUnreadCount(for: account)
        let hasNickname = !account.displayName.isEmpty && account.displayName != account.email

        return Button {
            appState.openAccount(account.id)
            bringMainWindowToFront()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    MailboxStatusIndicator(status: status)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(hasNickname ? account.displayName : account.email)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(rowSubtitle(account: account, status: status))
                            .font(.caption2)
                            .foregroundStyle(status.kind == .error ? Color.red : Color.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 6)
                    if unread > 0 {
                        Text(unread.formatted())
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.accentColor, in: Capsule())
                    }
                }

                if status.kind == .syncing {
                    Group {
                        if let fraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView()
                        }
                    }
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .padding(.leading, 20)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(MenuBarRowButtonStyle())
    }

    private func rowSubtitle(account: MailAccount, status: MailboxStatus) -> String {
        if status.kind == .syncing {
            return appState.syncProgressMessage(for: account) ?? "Syncing…"
        }
        if status.kind == .error, let error = account.lastError, !error.isEmpty {
            return error
        }
        let stats = appState.cacheStats(for: account)
        if let synced = stats.lastSyncedAt {
            return "Synced \(synced.formatted(.relative(presentation: .named)))"
        }
        return account.email
    }

    private func inboxUnreadCount(for account: MailAccount) -> Int {
        let folders = appState.mailFolders(for: account)
        if let inbox = folders.first(where: { MailboxMatcher.kind(ofName: $0.name) == .inbox }),
           let unseen = inbox.unseen {
            return max(unseen, 0)
        }
        return 0
    }

    // MARK: - Footer

    private var footerActions: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                footerPillButton("Open MailMCP", systemImage: "macwindow") {
                    bringMainWindowToFront()
                }
                footerPillButton("Search", systemImage: "magnifyingglass") {
                    appState.pendingSearchOpen = true
                    appState.searchFocusRequest += 1
                    bringMainWindowToFront()
                }
                .disabled(!appState.isUnlocked)
                footerPillButton("Settings", systemImage: "gearshape") {
                    openSettingsPane(.safety)
                }
                .disabled(!appState.isUnlocked)
            }

            Button {
                appState.requestMenuBarQuit()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "power")
                        .font(.caption)
                    Text("Quit MailMCP")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Text("Disconnects agents")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(MenuBarRowButtonStyle())
        }
    }

    private func footerPillButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
                Text(title)
                    .font(.caption2)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(MenuBarTileButtonStyle())
    }

    // MARK: - Window Helpers

    private func openSettingsPane(_ pane: SettingsPane) {
        if appState.isUnlocked {
            appState.openSettings(pane)
        }
        bringMainWindowToFront()
    }

    private func bringMainWindowToFront() {
        DockVisibilityController.prepareForMainWindow()
        dismiss()
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            MailMCPAppDelegate.mainWindow()?.makeKeyAndOrderFront(nil)
        }
    }
}

private struct MenuBarRowButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        configuration.isPressed
                            ? Color.primary.opacity(0.12)
                            : (hovered ? Color.primary.opacity(0.07) : Color.clear)
                    )
            )
            .onHover { hovered = $0 }
    }
}

private struct MenuBarCardButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.85 : 1.0)
            .brightness(hovered ? 0.03 : 0)
            .onHover { hovered = $0 }
    }
}

private struct MenuBarTileButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        configuration.isPressed
                            ? Color.primary.opacity(0.14)
                            : (hovered ? Color.primary.opacity(0.09) : Color.primary.opacity(0.045))
                    )
            )
            .onHover { hovered = $0 }
    }
}
