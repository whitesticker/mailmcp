import AppKit
import SwiftUI

/// Pure helpers for standalone message viewer windows (titles, identifiers, and cascaded frame placement).
enum StandaloneMessageWindowLayout {
    static let identifierPrefix = "standalone-message:"
    static let defaultContentSize = NSSize(width: 780, height: 700)
    static let minContentSize = NSSize(width: 520, height: 420)
    static let cascadeStep: CGFloat = 28
    static let cascadeCycle = 6

    static func windowIdentifier(for link: MessageLink) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("\(identifierPrefix)\(link.accountID.uuidString):\(link.messageID)")
    }

    static func isStandaloneWindowIdentifier(_ identifier: NSUserInterfaceItemIdentifier?) -> Bool {
        identifier?.rawValue.hasPrefix(identifierPrefix) == true
    }

    static func windowTitle(for subject: String?) -> String {
        guard let trimmed = subject?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return "(no subject)"
        }
        return trimmed
    }

    static func windowSubtitle(accountEmail: String?, folder: String?) -> String {
        guard let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty else {
            return ""
        }
        guard let folder = folder?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty else {
            return email
        }
        return "\(email) · \(ReaderFolders.title(for: folder))"
    }

    static func cascadedOrigin(windowSize: NSSize, visibleFrame: NSRect, cascadeIndex: Int) -> NSPoint {
        let offset = CGFloat(cascadeIndex % cascadeCycle) * cascadeStep
        let margin: CGFloat = 20
        let rawX = round(visibleFrame.midX - windowSize.width / 2 + offset)
        let rawY = round(visibleFrame.midY - windowSize.height / 2 - offset)
        let maxX = max(visibleFrame.minX + margin, visibleFrame.maxX - windowSize.width - margin)
        let maxY = max(visibleFrame.minY + margin, visibleFrame.maxY - windowSize.height - margin)
        return NSPoint(
            x: max(visibleFrame.minX + margin, min(rawX, maxX)),
            y: max(visibleFrame.minY + margin, min(rawY, maxY))
        )
    }
}

/// Manages standalone `NSWindow` instances opened from `mailmcp://message` links.
/// Deduplicates windows by `MessageLink`, cascades multiple open emails, and closes all windows when vaults lock.
@MainActor
final class StandaloneMessageWindowController: NSObject, NSWindowDelegate {
    static let shared = StandaloneMessageWindowController()

    private struct Entry {
        let window: NSWindow
        let model: MailboxReaderModel
    }

    private var entries: [MessageLink: Entry] = [:]
    private var cascadeIndex = 0

    static func isStandaloneMessageWindow(_ window: NSWindow) -> Bool {
        StandaloneMessageWindowLayout.isStandaloneWindowIdentifier(window.identifier)
    }

    var openLinks: Set<MessageLink> {
        Set(entries.keys)
    }

    func open(link: MessageLink, appState: AppState) {
        DockVisibilityController.prepareForMainWindow()

        if let existing = entries[link], existing.window.isVisible {
            existing.window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let account = appState.account(id: link.accountID)
        let initialFolder = account.map {
            appState.linkFolder(message: nil, messageID: link.messageID, account: $0)
        } ?? (MessageLocator.parse(link.messageID).imapFolder ?? "INBOX")

        let model = MailboxReaderModel(
            accountID: link.accountID,
            folder: initialFolder,
            tag: nil,
            isSearchHost: true
        )
        model.onMutation = { [weak appState] _ in
            appState?.cacheRevision += 1
        }

        var winRef: NSWindow?
        let loadMessage: () -> Void = { [weak model, weak appState] in
            guard let model, let appState else { return }
            model.loadStandaloneMessage(messageID: link.messageID, appState: appState) { [weak winRef, weak appState] message in
                guard let win = winRef else { return }
                win.title = StandaloneMessageWindowLayout.windowTitle(for: message.subject)
                if let appState, let acct = appState.account(id: link.accountID) {
                    let resolvedFolder = appState.linkFolder(message: message, messageID: link.messageID, account: acct)
                    win.subtitle = StandaloneMessageWindowLayout.windowSubtitle(
                        accountEmail: acct.email,
                        folder: resolvedFolder
                    )
                }
            }
        }

        let contentView = StandaloneMessageWindowView(
            model: model,
            onRetry: loadMessage,
            onClose: { winRef?.close() }
        )
        .environmentObject(appState)

        let hosting = NSHostingController(rootView: contentView)
        let window = NSWindow(contentViewController: hosting)
        winRef = window
        window.identifier = StandaloneMessageWindowLayout.windowIdentifier(for: link)
        window.title = account == nil ? "Message Unavailable" : "Loading message…"
        window.subtitle = StandaloneMessageWindowLayout.windowSubtitle(
            accountEmail: account?.email,
            folder: account == nil ? nil : initialFolder
        )
        window.toolbarStyle = .unified
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(StandaloneMessageWindowLayout.defaultContentSize)
        window.contentMinSize = StandaloneMessageWindowLayout.minContentSize
        window.delegate = self

        let screen = NSApp.keyWindow?.screen ?? MailMCPAppDelegate.mainWindow()?.screen ?? NSScreen.main
        if let visibleFrame = screen?.visibleFrame {
            let origin = StandaloneMessageWindowLayout.cascadedOrigin(
                windowSize: window.frame.size,
                visibleFrame: visibleFrame,
                cascadeIndex: cascadeIndex
            )
            cascadeIndex += 1
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }

        entries[link] = Entry(window: window, model: model)
        loadMessage()

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeAll() {
        let activeWindows = entries.values.map(\.window)
        for window in activeWindows {
            window.close()
        }
        entries.removeAll()
        cascadeIndex = 0
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if let key = entries.first(where: { $0.value.window === closing })?.key {
            entries[key]?.model.stop()
            entries.removeValue(forKey: key)
        }
        if entries.isEmpty {
            cascadeIndex = 0
        }
    }
}

/// Standalone message viewer content:
/// - Single-message default with an on-demand thread toggle strip when the message belongs to a multi-message conversation
/// - Compact toolbar (Read/Unread, Star/Unstar, Tag); ⌘F triggers in-message find without a toolbar button
/// - Hidden scrollbars for a clean reading surface
private struct StandaloneMessageWindowView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: MailboxReaderModel
    let onRetry: () -> Void
    let onClose: () -> Void

    private var hasThread: Bool {
        model.conversation.count > 1 && !model.isLoadingMessage && model.messageError == nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if hasThread {
                threadToggleStrip
                Divider()
            }

            if let error = model.messageError, model.openMessage == nil {
                ContentUnavailableView {
                    Label("Couldn’t Open Message", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Retry", action: onRetry)
                    Button("Close Window", action: onClose)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MessageReadingPane(model: model, hideScrollIndicators: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .toolbar {
            StandaloneMessageToolbar(model: model)
        }
        .modifier(ReaderAlerts(model: model))
        .onChange(of: appState.cacheRevision) { _, _ in
            model.refreshTags()
        }
    }

    private var threadToggleStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.caption)
                .foregroundStyle(.secondary)
            if model.showsConversation {
                Text("Showing full conversation (\(model.conversation.count) messages) · Linked message highlighted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("Part of a \(model.conversation.count)-message conversation")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(model.showsConversation ? "Show Linked Message Only" : "Show Full Thread (\(model.conversation.count))") {
                withAnimation(.easeInOut(duration: 0.2)) {
                    model.setShowsConversation(!model.showsConversation)
                }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.accentColor.opacity(0.06))
    }
}

/// Compact toolbar for standalone message viewer: Read/Unread, Star/Unstar, and Tag only.
/// In-message find remains available via ⌘F without occupying a toolbar button.
private struct StandaloneMessageToolbar: ToolbarContent {
    @ObservedObject var model: MailboxReaderModel

    var body: some ToolbarContent {
        ToolbarItemGroup {
            Button {
                model.toggleRead(id: model.selectedID)
            } label: {
                if model.isUnread(model.selectedID) {
                    Label("Mark as Read", systemImage: "envelope.open")
                } else {
                    Label("Mark as Unread", systemImage: "envelope.badge")
                }
            }
            .help(model.isUnread(model.selectedID) ? "Mark as Read" : "Mark as Unread")
            .keyboardShortcut("u", modifiers: [.shift, .command])
            .disabled(model.selectedSummary == nil)

            Button {
                model.toggleStar(id: model.selectedID)
            } label: {
                if model.isStarred(model.selectedID) {
                    Label("Remove Star", systemImage: "star.fill")
                        .foregroundStyle(.yellow)
                } else {
                    Label("Star", systemImage: "star")
                }
            }
            .help(model.isStarred(model.selectedID) ? "Remove Star" : "Star")
            .keyboardShortcut("l", modifiers: [.shift, .command])
            .disabled(model.selectedSummary == nil)

            Menu {
                if let id = model.selectedID {
                    TagMenuItems(model: model, id: id, conversation: model.showsConversation)
                }
            } label: {
                Label("Tag", systemImage: "tag")
            }
            .help(model.showsConversation ? "Tag this conversation" : "Tag this message")
            .disabled(model.selectedSummary == nil)
        }
    }
}
