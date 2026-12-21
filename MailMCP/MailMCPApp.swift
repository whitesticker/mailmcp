import AppKit
import SwiftUI

@main
struct MailMCPEntry {
    static func main() {
        if CommandLine.arguments.contains("--mcp") {
            MCPShim.run()
        } else {
            UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
            MailMCPApp.main()
        }
    }
}

struct MailMCPApp: App {
    @NSApplicationDelegateAdaptor(MailMCPAppDelegate.self) private var appDelegate
    private let appState = AppState.shared
    private let mcpActivity = MCPActivityStore.shared

    var body: some Scene {
        Window("MailMCP", id: "main") {
            RootView()
                .environmentObject(appState)
                .environmentObject(mcpActivity)
        }
        .handlesExternalEvents(matching: [])
        .commands {
            SettingsCommands(appState: appState, unlockState: appState.unlockState)
        }

        MenuBarExtra {
            MenuBarView()
                .environmentObject(appState)
                .environmentObject(mcpActivity)
        } label: {
            MenuBarStatusLabel(mcpActivity: mcpActivity)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Observes `MCPActivityStore` in isolation so MCP activity updates never re-evaluate `MailMCPApp.body`.
private struct MenuBarStatusLabel: View {
    @ObservedObject var mcpActivity: MCPActivityStore

    var body: some View {
        Label("MailMCP", systemImage: mcpActivity.agentCount > 0 ? "envelope.fill" : "envelope")
    }
}

/// Replaces the default Settings… item so ⌘, opens the in-window Settings column.
/// Observes only `UnlockStateModel` so high-frequency `AppState` changes never rebuild the menu bar.
private struct SettingsCommands: Commands {
    let appState: AppState
    @ObservedObject var unlockState: UnlockStateModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                DockVisibilityController.prepareForMainWindow()
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
                MailMCPAppDelegate.mainWindow()?.makeKeyAndOrderFront(nil)
                appState.pendingSettingsOpen = true
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(!unlockState.isUnlocked)
        }
        CommandGroup(after: .textEditing) {
            Button("Find…") {
                if let keyWindow = NSApp.keyWindow,
                   StandaloneMessageWindowController.isStandaloneMessageWindow(keyWindow) || Self.isFocusInEmailView() {
                    appState.requestInMessageFind(inWindowNumber: keyWindow.windowNumber)
                } else {
                    DockVisibilityController.prepareForMainWindow()
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                    MailMCPAppDelegate.mainWindow()?.makeKeyAndOrderFront(nil)
                    appState.pendingSearchOpen = true
                    appState.searchFocusRequest += 1
                }
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!unlockState.isUnlocked)

            Button("Search All Mail…") {
                DockVisibilityController.prepareForMainWindow()
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
                MailMCPAppDelegate.mainWindow()?.makeKeyAndOrderFront(nil)
                appState.pendingSearchOpen = true
                appState.searchFocusRequest += 1
            }
            .keyboardShortcut("f", modifiers: [.shift, .command])
            .disabled(!unlockState.isUnlocked)
        }
        CommandGroup(replacing: .help) {}
    }

    private static func isFocusInEmailView() -> Bool {
        guard let keyWindow = NSApp.keyWindow, let first = keyWindow.firstResponder else { return false }
        var current: NSResponder? = first
        while let responder = current {
            if responder is MailHTMLView.FittingWebView {
                return true
            }
            if let view = responder as? NSView {
                if view.identifier == MessageReadingPaneMarker.identifier {
                    return true
                }
                if String(describing: type(of: view)).contains("WKWebView")
                    || String(describing: type(of: view)).contains("WKContentView") {
                    return true
                }
            }
            current = responder.nextResponder
        }
        return false
    }
}

/// Decides whether MailMCP should terminate immediately vs. park in the Menu Bar on `⌘Q`.
/// Never blocks macOS system events (restart, shut down, log out, OS updates) or external quit AppleEvents.
enum AppTerminationPolicy {
    static let quitApplicationEventID: AEEventID = 0x71756974 // 'quit' (kAEQuitApplication)
    static let quitReasonKeyword: AEKeyword = 0x71757472      // 'qutr' (kAEQuitReason)

    static let logOutReason: OSType = 0x6C6F676F              // 'logo' (kAELogOut)
    static let reallyLogOutReason: OSType = 0x726C676F        // 'rlgo' (kAEReallyLogOut)
    static let showRestartDialogReason: OSType = 0x72727374   // 'rrst' (kAEShowRestartDialog)
    static let restartReason: OSType = 0x72657374             // 'rest' (kAERestart)
    static let showShutdownDialogReason: OSType = 0x7273646E  // 'rsdn' (kAEShowShutdownDialog)
    static let shutDownReason: OSType = 0x73687574            // 'shut' (kAEShutDown)

    static let systemQuitReasons: Set<OSType> = [
        logOutReason,
        reallyLogOutReason,
        showRestartDialogReason,
        restartReason,
        showShutdownDialogReason,
        shutDownReason,
    ]

    static func shouldTerminateImmediately(
        isTerminatingFromMenuBar: Bool,
        keepRunningOnCommandQ: Bool,
        isSystemPoweringOff: Bool,
        appleEventID: AEEventID?,
        quitReason: OSType?
    ) -> Bool {
        if isTerminatingFromMenuBar || !keepRunningOnCommandQ || isSystemPoweringOff {
            return true
        }
        if let quitReason, systemQuitReasons.contains(quitReason) {
            return true
        }
        if appleEventID == quitApplicationEventID {
            return true
        }
        return false
    }
}

final class MailMCPAppDelegate: NSObject, NSApplicationDelegate {
    private var windowObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isSystemPoweringOff = false
    @MainActor static var openMainWindowAction: (() -> Void)?

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AttachmentFiles.removeLeftovers()
        MainActor.assumeIsolated {
            KeychainWrap.purgeKnownItems(vaultIDs: AppState.shared.registry.vaults.map(\.id))
            AppState.shared.standaloneMessageOpener = { link in
                StandaloneMessageWindowController.shared.open(link: link, appState: AppState.shared)
            }
        }
        if !Self.isRunningTests {
            MCPSocketHost.shared.start()
            installWindowObservers()
            installWorkspaceObservers()
        }
        DispatchQueue.main.async {
            Self.closeExtraMainWindows()
            WindowMorphController.applyInitialSize(isUnlocked: AppState.shared.isUnlocked)
            DockVisibilityController.sync(hideWhenClosed: AppState.shared.hideDockIconWhenClosed)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            let state = AppState.shared
            for url in urls {
                if state.handleMessageURL(url) {
                    if !state.isUnlocked || state.errorMessage != nil {
                        DockVisibilityController.prepareForMainWindow()
                        NSApp.activate(ignoringOtherApps: true)
                        if let window = Self.mainWindow() {
                            window.makeKeyAndOrderFront(nil)
                        } else {
                            Self.openMainWindowAction?()
                        }
                    }
                } else {
                    _ = OAuthBrowserFlow.handle(url: url)
                }
            }
        }
    }

    private func installWindowObservers() {
        let center = NotificationCenter.default
        let willClose = center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard DockVisibilityController.isMainAppWindow(window) else { return }
                DockVisibilityController.sync(hideWhenClosed: AppState.shared.hideDockIconWhenClosed, excluding: window)
            }
        }
        let didBecomeKey = center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard DockVisibilityController.isMainAppWindow(window) else { return }
                DockVisibilityController.sync(hideWhenClosed: AppState.shared.hideDockIconWhenClosed)
            }
        }
        windowObservers = [willClose, didBecomeKey]
    }

    private func installWorkspaceObservers() {
        let willPowerOff = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.isSystemPoweringOff = true
        }
        workspaceObservers = [willPowerOff]
    }

    static func mainWindow() -> NSWindow? {
        NSApp.windows.first { window in
            window.canBecomeMain
                && window.identifier?.rawValue != "recent-calls"
                && !StandaloneMessageWindowLayout.isStandaloneWindowIdentifier(window.identifier)
        }
    }

    static func closeExtraMainWindows() {
        let mains = NSApp.windows.filter { window in
            window.canBecomeMain
                && window.identifier?.rawValue != "recent-calls"
                && !StandaloneMessageWindowLayout.isStandaloneWindowIdentifier(window.identifier)
        }
        for extra in mains.dropFirst() {
            extra.close()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if !Self.isRunningTests {
            MCPSocketHost.shared.stop()
        }
        MainActor.assumeIsolated {
            MCPActivityStore.shared.flushPendingSaveSync()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let state = AppState.shared
            let appleEvent = NSAppleEventManager.shared().currentAppleEvent
            let quitReason = appleEvent?.attributeDescriptor(forKeyword: AppTerminationPolicy.quitReasonKeyword)?.typeCodeValue
            if AppTerminationPolicy.shouldTerminateImmediately(
                isTerminatingFromMenuBar: state.isTerminatingFromMenuBar,
                keepRunningOnCommandQ: state.keepRunningOnCommandQ,
                isSystemPoweringOff: isSystemPoweringOff,
                appleEventID: appleEvent?.eventID,
                quitReason: quitReason
            ) {
                return .terminateNow
            }
            for window in NSApp.windows where window.canBecomeMain {
                window.close()
            }
            state.noteCommandQParked()
            DockVisibilityController.sync(hideWhenClosed: state.hideDockIconWhenClosed)
            return .terminateCancel
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated {
            DockVisibilityController.prepareForMainWindow()
        }
        if let window = Self.mainWindow() {
            window.makeKeyAndOrderFront(nil)
        }
        Self.closeExtraMainWindows()
        return true
    }
}

@MainActor
enum WindowMorphController {
    static let lockedSize = NSSize(width: 360, height: 420)
    static let unlockedSize = NSSize(width: 1240, height: 720)
    static let unlockedMinSize = NSSize(width: 1100, height: 560)

    static func applyInitialSize(isUnlocked: Bool) {
        guard let window = MailMCPAppDelegate.mainWindow() else { return }
        transition(window: window, toUnlocked: isUnlocked, animated: false)
    }

    static func transition(toUnlocked: Bool, animated: Bool = true) {
        guard let window = MailMCPAppDelegate.mainWindow() else { return }
        transition(window: window, toUnlocked: toUnlocked, animated: animated)
    }

    private static func transition(window: NSWindow, toUnlocked: Bool, animated: Bool) {
        let targetContentSize = toUnlocked ? unlockedSize : lockedSize
        if !toUnlocked {
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.contentMinSize = lockedSize
            window.contentMaxSize = lockedSize
        } else {
            window.titlebarAppearsTransparent = false
            window.titleVisibility = .visible
            window.isMovableByWindowBackground = false
            window.contentMinSize = unlockedMinSize
            window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }

        var targetFrameRect = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetContentSize))
        if toUnlocked, let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            targetFrameRect.size.width = min(targetFrameRect.width, visible.width - 24)
            targetFrameRect.size.height = min(targetFrameRect.height, visible.height - 24)
        }
        let currentFrame = window.frame
        var newOrigin = NSPoint(
            x: round(currentFrame.midX - targetFrameRect.width / 2),
            y: round(currentFrame.midY - targetFrameRect.height / 2)
        )

        if let screen = window.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            newOrigin.x = max(visible.minX + 12, min(newOrigin.x, visible.maxX - targetFrameRect.width - 12))
            newOrigin.y = max(visible.minY + 12, min(newOrigin.y, visible.maxY - targetFrameRect.height - 12))
        }

        let newFrame = NSRect(origin: newOrigin, size: targetFrameRect.size)
        window.setFrame(newFrame, display: true, animate: animated)
    }
}

private struct BehindWindowBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .fullScreenUI
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct LoginWindowGlass: ViewModifier {
    let active: Bool
    let success: Bool

    func body(content: Content) -> some View {
        content
            .containerBackground(for: .window) {
                if active {
                    ZStack {
                        BehindWindowBackdrop()
                        Color.green
                            .opacity(success ? 0.38 : 0)
                            .animation(.easeInOut(duration: 0.3), value: success)
                    }
                } else {
                    Color(nsColor: .windowBackgroundColor)
                }
            }
            .toolbarBackgroundVisibility(active ? .hidden : .automatic, for: .windowToolbar)
    }
}

struct RootView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var showWorkspace = false
    @State private var unlockTransitionTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            if showWorkspace {
                ContentView()
                    .frame(minWidth: 1100, idealWidth: 1240, maxWidth: .infinity, minHeight: 560, idealHeight: 720, maxHeight: .infinity)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else {
                OnboardingView()
                    .frame(width: 360, height: 420)
                    .transition(.opacity.combined(with: .scale(scale: 1.04)))
            }
        }
        .modifier(LoginWindowGlass(active: !showWorkspace, success: appState.isUnlocked))
        .onAppear {
            MailMCPAppDelegate.openMainWindowAction = { openWindow(id: "main") }
            showWorkspace = appState.isUnlocked
            DispatchQueue.main.async {
                WindowMorphController.applyInitialSize(isUnlocked: appState.isUnlocked)
            }
        }
        .onChange(of: appState.isUnlocked) { _, unlocked in
            unlockTransitionTask?.cancel()
            if unlocked {
                unlockTransitionTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled, appState.isUnlocked else { return }
                    WindowMorphController.transition(toUnlocked: true, animated: true)
                    // The split view must first lay out at full size; built mid-resize, its sidebar rows stay squeezed.
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard !Task.isCancelled, appState.isUnlocked else { return }
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                        showWorkspace = true
                    }
                    appState.openPendingMessageLink()
                }
            } else {
                RecentCallsWindowController.shared.close()
                StandaloneMessageWindowController.shared.closeAll()
                // The workspace (at least 1100 wide) has to be gone before the window is capped at the lock size, and the
                // resize can't run inside this view update: either way AppKit loops on constraints and aborts.
                showWorkspace = false
                unlockTransitionTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard !Task.isCancelled, !appState.isUnlocked else { return }
                    WindowMorphController.transition(toUnlocked: false, animated: true)
                }
            }
        }
        .alert("Error", isPresented: Binding(
            get: { appState.errorMessage != nil },
            set: { if !$0 { appState.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { appState.errorMessage = nil }
        } message: {
            Text(appState.errorMessage ?? "")
        }
        .alert("Vault conflict", isPresented: Binding(
            get: { appState.conflictMessage != nil },
            set: { if !$0 { appState.conflictMessage = nil } }
        )) {
            Button("OK", role: .cancel) { appState.conflictMessage = nil }
        } message: {
            Text(appState.conflictMessage ?? "")
        }
        .sheet(item: $appState.pendingMerge) { _ in
            MergeVaultView()
                .environmentObject(appState)
        }
    }
}
