import AppKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers

/// Private temporary folders for attachments being previewed or opened in another app.
enum AttachmentFiles {
    enum Purpose: String {
        case preview = "Preview"
        case open = "Open"
    }

    private static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MailMCP Attachments", isDirectory: true)
    }

    static func newFolder(for purpose: Purpose) throws -> URL {
        let folder = root.appendingPathComponent(purpose.rawValue, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    static func remove(_ files: some Sequence<URL>) {
        for file in files {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
    }

    /// Copies left from earlier runs; files opened in other apps can't be removed while those apps use them.
    static func removeLeftovers() {
        try? FileManager.default.removeItem(at: root)
    }

    static func icon(for attachment: MailAttachmentMeta) -> NSImage {
        NSWorkspace.shared.icon(for: type(filename: attachment.filename, mimeType: attachment.mimeType))
    }

    static func type(filename: String, mimeType: String) -> UTType {
        UTType(filenameExtension: (filename as NSString).pathExtension) ?? UTType(mimeType: mimeType) ?? .data
    }

    static func safeFilename(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? "attachment" + cleaned : cleaned
    }

    /// Fetches an attachment off the main thread and writes it to `url`, marked as downloaded like Mail's files.
    static func write(
        _ attachmentID: String,
        filename: String,
        messageID: String,
        expectedSize: Int? = nil,
        from mail: any MailProviding,
        to url: URL,
        onProgress: (@Sendable (Double?) -> Void)? = nil
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try await fetch(
                attachmentID,
                filename: filename,
                messageID: messageID,
                expectedSize: expectedSize,
                from: mail,
                onProgress: onProgress
            ).write(to: url, options: .atomic)
        }.value
        markQuarantined(url)
    }

    /// A temporary copy written right away from the stored message source; nil when it must be downloaded.
    static func storedCopy(accountID: UUID, messageID: String, attachmentID: String, filename: String) -> URL? {
        guard attachmentID.hasPrefix("imap:"),
              let stored = MailboxCacheStore.shared.storedEML(accountID: accountID, id: messageID), stored.level == .full,
              let part = MIMEParser.partData(raw: stored.data, section: String(attachmentID.dropFirst("imap:".count))),
              let folder = try? newFolder(for: .open) else { return nil }
        let url = folder.appendingPathComponent(safeFilename(filename))
        guard (try? part.data.write(to: url, options: .atomic)) != nil else { return nil }
        markQuarantined(url)
        return url
    }

    /// The file itself when `now` can write it, else a promise Finder and other apps fill on drop.
    @MainActor
    static func dragItem(
        filename: String,
        mimeType: String,
        now: () -> URL?,
        later: @escaping @MainActor () async throws -> URL
    ) -> NSItemProvider {
        if let url = now(), let item = NSItemProvider(contentsOf: url) {
            item.suggestedName = filename
            return item
        }
        let item = NSItemProvider()
        item.suggestedName = filename
        item.registerFileRepresentation(
            forTypeIdentifier: type(filename: filename, mimeType: mimeType).identifier,
            fileOptions: [],
            visibility: .all
        ) { done in
            Task { @MainActor in
                do {
                    done(try await later(), false, nil)
                } catch {
                    done(nil, false, error)
                }
            }
            return nil
        }
        return item
    }

    private static func fetch(
        _ attachmentID: String,
        filename: String,
        messageID: String,
        expectedSize: Int?,
        from mail: any MailProviding,
        onProgress: (@Sendable (Double?) -> Void)?
    ) async throws -> Data {
        if let cached = mail as? CachedMailProvider,
           let part = try await cached.attachmentBytes(messageID: messageID, attachmentID: attachmentID, onProgress: onProgress) {
            return part.data
        }
        let payload: MailAttachmentData
        if let progressive = mail as? any AttachmentProgressProviding {
            payload = try await progressive.getAttachment(
                messageID: messageID,
                attachmentID: attachmentID,
                expectedSize: expectedSize,
                onProgress: onProgress ?? { _ in }
            )
        } else {
            onProgress?(nil)
            payload = try await mail.getAttachment(messageID: messageID, attachmentID: attachmentID)
            onProgress?(1)
        }
        var base64 = payload.dataBase64
        if base64.count % 4 != 0 {
            base64 += String(repeating: "=", count: 4 - base64.count % 4)
        }
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            throw MailMCPError.invalidInput("The attachment “\(filename)” could not be decoded.")
        }
        return data
    }

    private static func markQuarantined(_ url: URL) {
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
            kLSQuarantineAgentNameKey as String: "MailMCP"
        ]
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }
}

enum AttachmentDownloadState: Equatable, Sendable {
    case idle
    case downloading(progress: Double?)
    case failed(String)

    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}

struct AttachmentBatchProgress: Equatable, Sendable {
    var completed: Int
    var total: Int
    var currentFilename: String

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(max(Double(completed) / Double(total), 0), 1)
    }
}

struct AttachmentFailureBanner: Equatable, Sendable {
    var attachment: MailAttachmentMeta
    var message: String
    var destinationURL: URL?
}

/// Attachments the way Mail shows them: file icons with name and size under the message. Click selects; Space
/// opens Quick Look and the arrow keys step through; double-click opens in the default app; dragging or the context
/// menu saves.
struct AttachmentStrip: View {
    let message: MailMessage
    @ObservedObject var model: MailboxReaderModel
    @State private var selection: Int?
    @State private var focusRequest = 0
    @StateObject private var preview = AttachmentPreviewController()

    var body: some View {
        let batch = model.saveAllProgress[message.id]
        let failure = model.attachmentFailures[message.id]
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "paperclip")
                Text(summary)
                if let batch {
                    HStack(spacing: 6) {
                        ProgressView(value: batch.fraction)
                            .progressViewStyle(.linear)
                            .frame(width: 72)
                        Text("Saving \(min(batch.completed + 1, batch.total)) of \(batch.total)…")
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                }
                Spacer(minLength: 8)
                Button(batch != nil ? "Saving…" : "Save All…") {
                    model.saveAllAttachments(in: message)
                }
                .buttonStyle(.borderless)
                .disabled(batch != nil)
                .help("Save every attachment to a folder you choose")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let failure {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text("\(failure.attachment.filename): \(failure.message)")
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Retry") {
                        model.retryAttachmentFailure(in: message)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button {
                        model.dismissAttachmentFailure(for: message.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Dismiss")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.red.opacity(0.22), lineWidth: 1)
                )
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 4) {
                    ForEach(Array(message.attachments.enumerated()), id: \.element.id) { index, attachment in
                        tile(attachment, index: index)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            AttachmentKeyResponder(
                controller: preview,
                focusRequest: focusRequest,
                onSpace: togglePreview,
                onMove: move,
                onOpen: { if let selection { open(selection) } }
            )
        )
        .onAppear {
            configurePreview()
            model.refreshAttachmentLocalStates(for: message)
        }
        .onDisappear { preview.reset() }
        .onChange(of: message.id) { _, _ in
            selection = nil
            configurePreview()
            model.refreshAttachmentLocalStates(for: message)
        }
    }

    private var summary: String {
        let count = message.attachments.count
        let total = message.attachments.compactMap(\.size).reduce(0, +)
        let noun = count == 1 ? "1 Attachment" : "\(count) Attachments"
        return total > 0 ? "\(noun), \(ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file))" : noun
    }

    private func tile(_ attachment: MailAttachmentMeta, index: Int) -> some View {
        let selected = selection == index
        let downloadState = model.attachmentDownloadState(messageID: message.id, attachmentID: attachment.id)
        let localState = model.attachmentLocalState(messageID: message.id, attachmentID: attachment.id)
        let isUnavailable = localState == .unavailable && !downloadState.isDownloading

        return VStack(spacing: 3) {
            ZStack {
                Image(nsImage: AttachmentFiles.icon(for: attachment))
                    .resizable()
                    .frame(width: 44, height: 44)
                    .opacity(downloadState.isDownloading ? 0.42 : (isUnavailable ? 0.45 : 1.0))

                switch downloadState {
                case .downloading(let progress):
                    AttachmentProgressRing(progress: progress)
                case .failed:
                    badgeOverlay(systemImage: "exclamationmark.circle.fill", tint: .red)
                case .idle:
                    if localState == .remote {
                        badgeOverlay(systemImage: "icloud.and.arrow.down", tint: .secondary)
                    } else if localState == .unavailable {
                        badgeOverlay(systemImage: "exclamationmark.icloud", tint: .orange)
                    }
                }
            }
            .frame(width: 46, height: 46)

            Text(attachment.filename)
                .font(.caption)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 3)
                .background(RoundedRectangle(cornerRadius: 3).fill(selected ? Color.accentColor : .clear))
                .foregroundStyle(selected ? Color.white : (isUnavailable ? Color.secondary : Color.primary))

            if case .downloading(let progress) = downloadState {
                Text(progress.map { "Downloading \(Int(($0 * 100).rounded()))%" } ?? "Downloading…")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            } else if isUnavailable {
                Text("Not cached")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else if let size = attachment.size {
                Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 96)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.secondary.opacity(0.18) : .clear))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { open(index) }
        .simultaneousGesture(TapGesture().onEnded { select(index) })
        .onDrag { dragItem(attachment, index: index) }
        .contextMenu {
            Button("Quick Look") {
                select(index)
                preview.show(at: index)
            }
            .disabled(isUnavailable)
            Button("Open") { open(index) }
                .disabled(isUnavailable)
            Divider()
            Button("Save…") { model.saveAttachment(attachment, in: message) }
                .disabled(isUnavailable)
            Button("Save All…") { model.saveAllAttachments(in: message) }
        }
        .help(tileHelp(attachment: attachment, localState: localState, downloadState: downloadState))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private func badgeOverlay(systemImage: String, tint: Color) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(3)
                    .background(.regularMaterial, in: Circle())
                    .overlay(Circle().stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
            }
        }
    }

    private func tileHelp(
        attachment: MailAttachmentMeta,
        localState: AttachmentLocalState,
        downloadState: AttachmentDownloadState
    ) -> String {
        switch downloadState {
        case .downloading(let progress):
            if let progress {
                return "\(attachment.filename) — Downloading (\(Int((progress * 100).rounded()))%)"
            }
            return "\(attachment.filename) — Downloading from server…"
        case .failed(let error):
            return "\(attachment.filename) — Download failed: \(error)"
        case .idle:
            switch localState {
            case .cached:
                return "\(attachment.filename) (stored on this Mac) — Space to preview, double-click to open, drag to save"
            case .remote:
                return "\(attachment.filename) (on server — downloads when opened or saved) — Space to preview, double-click to open"
            case .unavailable:
                return "\(attachment.filename) — Not cached before this message was removed from the server"
            }
        }
    }

    private func configurePreview() {
        let message = message
        let model = model
        preview.configure(attachments: message.attachments) { attachment in
            try await model.temporaryCopy(of: attachment, in: message, purpose: .preview)
        } onIndexChange: { index in
            selection = index
        } onError: { error in
            model.actionError = error.localizedDescription
        }
    }

    private func select(_ index: Int) {
        selection = index
        focusRequest &+= 1
        preview.prefetch(index)
        preview.follow(index)
    }

    private func dragItem(_ attachment: MailAttachmentMeta, index: Int) -> NSItemProvider {
        select(index)
        let message = message
        let model = model
        return AttachmentFiles.dragItem(filename: attachment.filename, mimeType: attachment.mimeType) {
            preview.dragCopy(of: attachment)
                ?? AttachmentFiles.storedCopy(accountID: message.accountID, messageID: message.id, attachmentID: attachment.id, filename: attachment.filename)
        } later: {
            try await model.temporaryCopy(of: attachment, in: message, purpose: .open)
        }
    }

    private func move(_ delta: Int) {
        guard !message.attachments.isEmpty else { return }
        let next = min(max((selection ?? -1) + delta, 0), message.attachments.count - 1)
        select(next)
    }

    private func togglePreview() {
        if selection == nil, !message.attachments.isEmpty { select(0) }
        guard let selection else { return }
        preview.toggle(at: selection)
    }

    private func open(_ index: Int) {
        guard message.attachments.indices.contains(index) else { return }
        select(index)
        model.openAttachment(message.attachments[index], in: message)
    }
}

private struct AttachmentProgressRing: View {
    let progress: Double?

    var body: some View {
        ZStack {
            Circle()
                .fill(.regularMaterial)
                .frame(width: 26, height: 26)
                .overlay(Circle().stroke(Color.primary.opacity(0.1), lineWidth: 0.5))

            if let progress {
                Circle()
                    .stroke(Color.primary.opacity(0.16), lineWidth: 2.5)
                    .frame(width: 18, height: 18)
                Circle()
                    .trim(from: 0, to: min(max(progress, 0.04), 1))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 18, height: 18)
                    .animation(.easeOut(duration: 0.12), value: progress)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
            }
        }
    }
}

/// Feeds Quick Look one message's attachments, writing each to a temporary file the first time it's shown or selected.
@MainActor
final class AttachmentPreviewController: NSObject, ObservableObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private var attachments: [MailAttachmentMeta] = []
    private var load: ((MailAttachmentMeta) async throws -> URL)?
    private var onIndexChange: ((Int) -> Void)?
    private var onError: ((Error) -> Void)?
    private var files: [String: URL] = [:]
    /// Quick Look keeps the item it was handed, so a file that arrives later is filled into the same item.
    private var items: [String: AttachmentPreviewItem] = [:]
    private var loading: Set<String> = []
    private var index = 0

    func configure(
        attachments: [MailAttachmentMeta],
        load: @escaping (MailAttachmentMeta) async throws -> URL,
        onIndexChange: @escaping (Int) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        if attachments.map(\.id) != self.attachments.map(\.id) {
            reset()
            index = 0
        }
        self.attachments = attachments
        self.load = load
        self.onIndexChange = onIndexChange
        self.onError = onError
        if isPanelVisible { QLPreviewPanel.shared()?.reloadData() }
    }

    func reset() {
        AttachmentFiles.remove(files.values)
        files = [:]
        items = [:]
        loading = []
    }

    /// Starts writing the selected attachment's file so Space shows it without waiting.
    func prefetch(_ index: Int) {
        guard attachments.indices.contains(index) else { return }
        fetch(attachments[index], index: index)
    }

    /// A separate copy of an already written file for dragging out, since the receiver may move it.
    func dragCopy(of attachment: MailAttachmentMeta) -> URL? {
        guard let file = files[attachment.id], let folder = try? AttachmentFiles.newFolder(for: .open) else { return nil }
        let copy = folder.appendingPathComponent(file.lastPathComponent)
        return (try? FileManager.default.copyItem(at: file, to: copy)) != nil ? copy : nil
    }

    private var isPanelVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared()?.isVisible == true
    }

    func toggle(at index: Int) {
        if isPanelVisible {
            QLPreviewPanel.shared()?.orderOut(nil)
        } else {
            show(at: index)
        }
    }

    func show(at index: Int) {
        guard attachments.indices.contains(index), let panel = QLPreviewPanel.shared() else { return }
        self.index = index
        panel.makeKeyAndOrderFront(nil)
        panel.reloadData()
        panel.currentPreviewItemIndex = index
    }

    /// Keeps an open preview on the tile selected in the message.
    func follow(_ index: Int) {
        guard isPanelVisible, index != self.index, attachments.indices.contains(index) else { return }
        self.index = index
        QLPreviewPanel.shared()?.currentPreviewItemIndex = index
    }

    func beginControl(_ panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
    }

    func endControl(_ panel: QLPreviewPanel) {
        panel.dataSource = nil
        panel.delegate = nil
        reset()
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { attachments.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated {
            guard attachments.indices.contains(index) else { return nil }
            let attachment = attachments[index]
            if index != self.index {
                self.index = index
                onIndexChange?(index)
            }
            let item = items[attachment.id] ?? AttachmentPreviewItem(url: files[attachment.id], title: attachment.filename)
            items[attachment.id] = item
            if item.url == nil { fetch(attachment, index: index) }
            return item
        }
    }

    private func fetch(_ attachment: MailAttachmentMeta, index: Int) {
        guard files[attachment.id] == nil, let load, loading.insert(attachment.id).inserted else { return }
        Task { [weak self] in
            let result: Result<URL, Error>
            do {
                result = .success(try await load(attachment))
            } catch {
                result = .failure(error)
            }
            guard let self else { return }
            guard loading.remove(attachment.id) != nil else {
                // Reset while loading (another message, or the panel closed).
                if case .success(let file) = result { AttachmentFiles.remove([file]) }
                return
            }
            switch result {
            case .success(let file):
                files[attachment.id] = file
                items[attachment.id]?.url = file
                if isPanelVisible, self.index == index {
                    QLPreviewPanel.shared()?.refreshCurrentPreviewItem()
                }
            case .failure(let error):
                // A failed prefetch stays quiet; showing the attachment tries again.
                guard isPanelVisible, self.index == index else { return }
                QLPreviewPanel.shared()?.orderOut(nil)
                onError?(error)
            }
        }
    }
}

final class AttachmentPreviewItem: NSObject, QLPreviewItem {
    var url: URL?
    let title: String

    init(url: URL?, title: String) {
        self.url = url
        self.title = title
    }

    var previewItemURL: URL! { url }
    var previewItemTitle: String! { title }
}

/// An invisible view that takes keyboard focus once a tile is clicked, so Space, the arrow keys and Return reach the
/// strip, and that answers Quick Look's search up the responder chain for whoever controls the panel.
private struct AttachmentKeyResponder: NSViewRepresentable {
    let controller: AttachmentPreviewController
    let focusRequest: Int
    let onSpace: () -> Void
    let onMove: (Int) -> Void
    let onOpen: () -> Void

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.controller = controller
        view.onSpace = onSpace
        view.onMove = onMove
        view.onOpen = onOpen
        if view.focusRequest != focusRequest {
            view.focusRequest = focusRequest
            DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        }
    }

    final class KeyView: NSView {
        var controller: AttachmentPreviewController?
        var focusRequest = 0
        var onSpace: () -> Void = {}
        var onMove: (Int) -> Void = { _ in }
        var onOpen: () -> Void = {}

        override var acceptsFirstResponder: Bool { true }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 49: onSpace()
            case 123, 126: onMove(-1)
            case 124, 125 where !event.modifierFlags.contains(.command): onMove(1)
            case 125, 31 where event.modifierFlags.contains(.command): onOpen()
            case 36, 76: onOpen()
            default: super.keyDown(with: event)
            }
        }

        override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

        override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
            MainActor.assumeIsolated { controller?.beginControl(panel) }
        }

        override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
            MainActor.assumeIsolated { controller?.endControl(panel) }
        }
    }
}
