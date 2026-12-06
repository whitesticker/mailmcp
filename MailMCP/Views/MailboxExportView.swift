import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum MailboxExportDestinationPicker {
    static func defaultFilename(accountEmail: String, packaging: MailboxExportPackaging, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let stamp = formatter.string(from: date)
        let safeEmail = accountEmail
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = "MailMCP-Export-\(safeEmail.isEmpty ? "mailbox" : safeEmail)-\(stamp)"
        return packaging == .zip ? "\(base).zip" : base
    }

    @MainActor
    static func pick(accountEmail: String, packaging: MailboxExportPackaging) -> URL? {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        let suggested = defaultFilename(accountEmail: accountEmail, packaging: packaging)

        switch packaging {
        case .zip:
            let panel = NSSavePanel()
            panel.title = "Export Stored Mail"
            panel.prompt = "Export"
            panel.directoryURL = downloads
            panel.nameFieldStringValue = suggested
            panel.allowedContentTypes = [.zip]
            panel.canCreateDirectories = true
            return panel.runModal() == .OK ? panel.url : nil

        case .folder:
            let panel = NSOpenPanel()
            panel.title = "Choose Export Folder"
            panel.message = "MailMCP will create “\(suggested)” inside the selected folder."
            panel.prompt = "Export Here"
            panel.directoryURL = downloads
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let parent = panel.url else { return nil }
            return parent.appendingPathComponent(suggested, isDirectory: true)
        }
    }
}

/// Drop-in `Export` section for `AccountDetailView` (Mailbox Settings).
struct MailboxExportSection: View {
    let snapshot: MailboxExportSnapshot
    let status: MailboxExportStatus
    let onOpenExportSheet: () -> Void
    let onCancelExport: () -> Void

    var body: some View {
        Section {
            switch status {
            case .idle:
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Export stored mail from this Mac")
                                .font(.body)
                            Text("Offline export of cached messages only. Excludes local tags and kept copies of removed mail.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Export Stored Mail…") {
                            onOpenExportSheet()
                        }
                        .disabled(snapshot.totalMessages == 0)
                    }
                }

            case .exporting(let progress, let stage, let detail):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stage)
                                .font(.body.weight(.medium))
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer()
                        Button("Cancel") {
                            onCancelExport()
                        }
                        .controlSize(.small)
                    }
                    ProgressView(value: progress, total: 1.0)
                        .progressViewStyle(.linear)
                    HStack {
                        Text("Runs in the background — you can switch mailboxes while exporting.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

            case .completed(let outputURL, let exportedCount, let totalBytes, let includedSummary):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Export complete")
                                .font(.body.weight(.medium))
                            Text(
                                "Exported \(exportedCount.formatted()) message\(exportedCount == 1 ? "" : "s") (\(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))) to \(outputURL.lastPathComponent)."
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Text("Included: \(includedSummary) · Unencrypted")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    Button("Export Again…") {
                        onOpenExportSheet()
                    }
                }

            case .failed(let message):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Export failed")
                                .font(.body.weight(.medium))
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    Button("Try Again…") {
                        onOpenExportSheet()
                    }
                }
            }
        } header: {
            Text("Export")
        } footer: {
            Text("Exports are unencrypted (unlike your MailMCP vault) and are only available in the app.")
        }
    }
}

/// Sheet for configuring an offline mailbox export.
struct MailboxExportSheet: View {
    let snapshot: MailboxExportSnapshot
    @Binding var options: MailboxExportOptions
    let onCancel: () -> Void
    let onExport: (MailboxExportOptions) -> Void
    let onSyncAndExport: (MailboxExportOptions) -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Export Stored Mail")
                        .font(.headline)
                    HStack(spacing: 6) {
                        if snapshot.isSyncing {
                            ProgressView()
                                .controlSize(.mini)
                            Text("\(snapshot.accountEmail) · \(snapshot.syncProgressText ?? "Syncing…")")
                        } else if let last = snapshot.lastSyncedAt {
                            Text("\(snapshot.accountEmail) · Last synced \(last.formatted(.relative(presentation: .named)))")
                        } else {
                            Text("\(snapshot.accountEmail) · Not synced yet")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text("\(snapshot.coverageSummary) · \(snapshot.diskSizeText) on disk · \(snapshot.syncOptionTitle)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("One copy per message")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            Form {
                // 1. Message formats
                Section {
                    ExportOptionRow(
                        title: ".eml Folder",
                        badge: "Recommended",
                        isOn: $options.includeEML,
                        bullets: [
                            "Double-click opens directly in Apple Mail; Quick Look previews attachments; Spotlight indexes contents.",
                            "Stored once per message in its primary folder, with X-Gmail-Labels / X-MailMCP-Folders headers.",
                            "Large mailboxes produce many small files."
                        ]
                    )

                    ExportOptionRow(
                        title: "mbox Archive",
                        badge: nil,
                        isOn: $options.includeMbox,
                        bullets: [
                            "Standard archive format (like Google Takeout); imports into Apple Mail and Thunderbird.",
                            "Few files, deduplicated once per message with label/folder headers.",
                            "Not browsable as individual messages in Finder."
                        ]
                    )
                } header: {
                    Text("Message Formats")
                }

                // 4. Metadata & offline browsing
                Section {
                    ExportOptionRow(
                        title: "JSON Lines + Summary",
                        badge: nil,
                        isOn: $options.includeJSONL,
                        bullets: [
                            "Writes messages.jsonl and summary.json alongside exported mail.",
                            "Preserves read/starred state, all folders & server labels, and each message’s cached completeness level.",
                            "Compact and convenient for scripts or agents."
                        ]
                    )

                    ExportOptionRow(
                        title: "Static HTML Archive",
                        badge: nil,
                        isOn: $options.includeHTML,
                        bullets: [
                            "Read-only paginated listing, offline search, and message pages (index.html) viewable in any browser.",
                            "Remote images stay blocked for privacy.",
                            "Adds extra export time and disk space; cannot be re-imported into mail apps."
                        ]
                    )
                } header: {
                    Text("Metadata & Offline Browsing")
                }

                // 5. Packaging
                Section {
                    Picker("Output", selection: $options.packaging) {
                        ForEach(MailboxExportPackaging.allCases) { packaging in
                            Text(packaging.title).tag(packaging)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(options.packaging.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Packaging (Unencrypted)")
                }
            }
            .formStyle(.grouped)

            Divider()

            // Footer
            HStack(spacing: 10) {
                if options.hasAnyOutput {
                    Text("Selected: \(options.selectedTitles.joined(separator: ", ")) · \(options.packaging == .zip ? ".zip" : "folder")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text("Select at least one format or metadata option.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Spacer()
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                Button("Export…") {
                    onExport(options)
                }
                .disabled(!options.hasAnyOutput || snapshot.totalMessages == 0)
                Button(snapshot.isSyncing ? "Wait for Sync & Export…" : "Sync & Export…") {
                    onSyncAndExport(options)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!options.hasAnyOutput)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 640, height: 620)
    }
}

private struct ExportOptionRow: View {
    let title: String
    let badge: String?
    @Binding var isOn: Bool
    let bullets: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle(isOn: $isOn) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.body.weight(.medium))
                        if let badge {
                            Text(badge)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
            VStack(alignment: .leading, spacing: 3) {
                ForEach(bullets, id: \.self) { bullet in
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(bullet)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.leading, 22)
        }
        .padding(.vertical, 2)
    }
}
