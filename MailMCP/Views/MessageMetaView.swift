import AppKit
import SwiftUI

/// Subtle inline summary row shown inside a message's header: storage status, local size, folders, and auth badge.
struct MessageMetaSummaryBar: View {
    let meta: MessageMetaInfo
    let onInspect: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onInspect) {
                HStack(spacing: 4) {
                    Image(systemName: storageIcon)
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(storageSummaryText)
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(storageTint)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(storageTint.opacity(0.11), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(meta.storageLevel.detailLabel + " — Click for full message details")

            let folders = meta.displayFolders
            if !folders.isEmpty {
                HStack(spacing: 4) {
                    ForEach(folders.prefix(3), id: \.self) { folder in
                        HStack(spacing: 3) {
                            Image(systemName: "folder")
                                .font(.system(size: 9))
                            Text(folder)
                                .font(.caption2)
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.10), in: Capsule())
                    }
                    if folders.count > 3 {
                        Text("+\(folders.count - 3)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            if meta.authentication.hasAnySignal {
                Button(action: onInspect) {
                    HStack(spacing: 3) {
                        Image(systemName: authIcon)
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(authShortText)
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(authTint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(authTint.opacity(0.11), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("SPF: \(meta.authentication.spf.label) · DKIM: \(meta.authentication.dkim.label) · DMARC: \(meta.authentication.dmarc.label)")
            }
        }
        .padding(.top, 3)
    }

    private var storageSummaryText: String {
        let base = meta.storageLevel.shortLabel
        if let bytes = meta.localBytes, bytes > 0 {
            return "\(base) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        }
        if let bytes = meta.serverRawBytes, bytes > 0 {
            return "\(base) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        }
        return base
    }

    private var storageIcon: String {
        switch meta.storageLevel {
        case .full: return "internaldrive.fill"
        case .text: return "doc.text"
        case .headers: return "list.bullet.rectangle"
        case .removedLocalCopy: return "externaldrive.badge.checkmark"
        case .notCached: return "icloud"
        }
    }

    private var storageTint: Color {
        switch meta.storageLevel {
        case .full: return .secondary
        case .text: return .secondary
        case .headers: return .secondary
        case .removedLocalCopy: return .orange
        case .notCached: return .secondary
        }
    }

    private var authIcon: String {
        if meta.authentication.hasFailure { return "exclamationmark.shield.fill" }
        if meta.authentication.allPassed { return "checkmark.shield.fill" }
        return "shield"
    }

    private var authShortText: String {
        if meta.authentication.hasFailure { return "Auth warning" }
        if meta.authentication.allPassed { return "Verified" }
        return "Auth"
    }

    private var authTint: Color {
        if meta.authentication.hasFailure { return .red }
        if meta.authentication.allPassed { return .green }
        return .secondary
    }
}

/// Full per-message metadata popover shown when clicking the `ⓘ` button in a message's header.
struct MessageMetaPopover: View {
    let message: MailMessage
    let meta: MessageMetaInfo
    @State private var copiedField: String?
    @State private var rawSheetMode: RawViewerMode?

    enum RawViewerMode: String, Identifiable {
        case headers = "Raw Headers"
        case source = "Raw Source (.eml)"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Message Details", systemImage: "info.circle")
                    .font(.headline)
                Spacer()
                Text(meta.storageLevel.shortLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    storageSection
                    if !meta.displayFolders.isEmpty || !visibleLabels.isEmpty {
                        foldersAndLabelsSection
                    }
                    if meta.authentication.hasAnySignal {
                        authenticationSection
                    }
                    envelopeSection
                }
                .padding(14)
            }
            .frame(maxHeight: 420)

            if meta.rawHeaderText != nil || meta.hasRawSource {
                Divider()
                HStack(spacing: 8) {
                    if meta.rawHeaderText != nil {
                        Button("View Raw Headers") {
                            rawSheetMode = .headers
                        }
                        .controlSize(.small)
                    }
                    if meta.hasRawSource {
                        Button("View Raw Source…") {
                            rawSheetMode = .source
                        }
                        .controlSize(.small)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .frame(width: 400)
        .sheet(item: $rawSheetMode) { mode in
            MessageRawSourceSheet(message: message, meta: meta, mode: mode)
        }
    }

    private var storageSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Storage & Sync")
            metaRow("Cache", value: meta.storageLevel.detailLabel)
            if let local = meta.localBytes, local > 0 {
                metaRow("Local size", value: ByteCountFormatter.string(fromByteCount: local, countStyle: .file))
            }
            if let raw = meta.serverRawBytes, raw > 0 {
                metaRow("Server size", value: ByteCountFormatter.string(fromByteCount: raw, countStyle: .file))
            }
            if let updated = meta.updatedAt {
                metaRow("Cached at", value: updated.formatted(date: .abbreviated, time: .shortened))
            }
            if meta.isPinned {
                metaRow("Retention", value: "Pinned locally")
            }
        }
    }

    private var visibleLabels: [String] {
        var seen = Set(meta.displayFolders.map { $0.lowercased() })
        var out: [String] = []
        for label in meta.labels {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                out.append(trimmed)
            }
        }
        return out
    }

    private var foldersAndLabelsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Folders & Labels")
            FlowLayout(spacing: 5) {
                ForEach(meta.displayFolders, id: \.self) { folder in
                    Label(folder, systemImage: "folder")
                        .font(.caption)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                ForEach(visibleLabels, id: \.self) { label in
                    Text(label)
                        .font(.caption)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var authenticationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Authentication")
            HStack(spacing: 8) {
                authPill("SPF", status: meta.authentication.spf)
                authPill("DKIM", status: meta.authentication.dkim)
                authPill("DMARC", status: meta.authentication.dmarc)
            }
            if let raw = meta.authentication.rawAuthenticationResults, !raw.isEmpty {
                Text(raw)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
    }

    private func authPill(_ name: String, status: MessageAuthStatus) -> some View {
        let tint: Color = switch status {
        case .pass: .green
        case .fail: .red
        case .softfail, .neutral: .orange
        case .none, .unknown: .secondary
        }
        let icon: String = switch status {
        case .pass: "checkmark.circle.fill"
        case .fail: "xmark.circle.fill"
        case .softfail, .neutral: "exclamationmark.circle.fill"
        case .none, .unknown: "minus.circle"
        }
        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text("\(name): \(status.label)")
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(0.11), in: Capsule())
    }

    private var envelopeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Envelope & Identifiers")
            if let date = message.date {
                metaRow("Date", value: date.formatted(date: .complete, time: .standard))
            }
            if let replyTo = meta.replyTo {
                copyableRow("Reply-To", value: replyTo)
            }
            if let returnPath = meta.returnPath {
                copyableRow("Return-Path", value: returnPath)
            }
            if let rfcID = meta.rfcMessageID, !rfcID.isEmpty {
                copyableRow("Message-ID", value: rfcID, monospaced: true)
            }
            if let inReplyTo = meta.inReplyTo, !inReplyTo.isEmpty {
                copyableRow("In-Reply-To", value: inReplyTo, monospaced: true)
            }
            if let threadID = meta.threadID, !threadID.isEmpty {
                copyableRow("Thread ID", value: threadID, monospaced: true)
            }
            if let nativeID = meta.nativeID, !nativeID.isEmpty {
                copyableRow("Provider ID", value: nativeID, monospaced: true)
            }
            if let unsub = meta.listUnsubscribe {
                copyableRow("Unsubscribe", value: unsub)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
    }

    private func metaRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .trailing)
            Text(value)
                .font(.caption)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func copyableRow(_ label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .trailing)
            Text(value)
                .font(monospaced ? .system(.caption2, design: .monospaced) : .caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
                copiedField = label
                Task {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    if copiedField == label { copiedField = nil }
                }
            } label: {
                Image(systemName: copiedField == label ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
                    .foregroundStyle(copiedField == label ? Color.green : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Copy \(label)")
        }
    }
}

private struct MessageRawSourceSheet: View {
    let message: MailMessage
    let meta: MessageMetaInfo
    let mode: MessageMetaPopover.RawViewerMode
    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @State private var truncated = false
    @State private var loading = false
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(mode.rawValue)
                        .font(.headline)
                    Text(message.subject.isEmpty ? "(no subject)" : message.subject)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(text.isEmpty)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(14)

            if truncated {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                    Text("Showing the first 512 KB of the stored .eml source.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10))
            }

            Divider()

            if loading {
                ProgressView("Loading raw message…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Text(text.isEmpty ? "No raw data cached locally." : text)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
        .frame(minWidth: 680, minHeight: 460)
        .onAppear(perform: loadContent)
    }

    private func loadContent() {
        switch mode {
        case .headers:
            text = meta.rawHeaderText ?? ""
        case .source:
            loading = true
            let accountID = message.accountID
            let messageID = message.id
            Task.detached(priority: .userInitiated) {
                let preview = MailboxCacheStore.shared.rawEMLPreviewText(accountID: accountID, messageID: messageID)
                await MainActor.run {
                    text = preview?.text ?? (meta.rawHeaderText ?? "")
                    truncated = preview?.truncated ?? false
                    loading = false
                }
            }
        }
    }
}
