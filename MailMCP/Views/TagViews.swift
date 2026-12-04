import SwiftUI

extension TagColor {
    var color: Color {
        switch self {
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .mint: return .mint
        case .teal: return .teal
        case .blue: return .blue
        case .indigo: return .indigo
        case .purple: return .purple
        case .pink: return .pink
        case .brown: return .brown
        case .gray: return .gray
        }
    }

    var title: String { rawValue.capitalized }
}

struct TagChip: View {
    let name: String
    let color: TagColor?

    var body: some View {
        let tint = color?.color ?? .secondary
        Text(name)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .foregroundStyle(color == nil ? Color.secondary : tint)
            .background(Capsule().fill(tint.opacity(0.15)))
            .help("Tag: \(name)")
    }
}

/// A row of chips that shows the first few tags and counts the rest.
struct TagChips: View {
    let names: [String]
    let color: (String) -> TagColor?
    var limit = 3

    var body: some View {
        HStack(spacing: 4) {
            ForEach(names.prefix(limit), id: \.self) { name in
                TagChip(name: name, color: color(name))
            }
            if names.count > limit {
                Text("+\(names.count - limit)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .help(names.dropFirst(limit).joined(separator: ", "))
            }
        }
    }
}

struct NewTagRequest: Identifiable {
    let id = UUID()
    let messageID: String
    let conversation: Bool
}

/// Checkable tags for a message or conversation, plus New Tag.
struct TagMenuItems: View {
    @ObservedObject var model: MailboxReaderModel
    let id: String
    let conversation: Bool

    var body: some View {
        ForEach(model.allTags) { tag in
            Toggle(
                tag.name,
                isOn: Binding(
                    get: { model.hasTag(tag.name, id: id, conversation: conversation) },
                    set: { model.setTag(tag.name, $0, id: id, conversation: conversation) }
                )
            )
        }
        if !model.allTags.isEmpty { Divider() }
        Button("New Tag…") {
            model.newTagRequest = NewTagRequest(messageID: id, conversation: conversation)
        }
    }
}

/// Color, rename and delete for a tag in the sidebar.
struct TagManageMenu: View {
    let tag: TagSummary
    let rename: () -> Void
    let delete: () -> Void

    var body: some View {
        Menu("Color") {
            ForEach(TagColor.allCases, id: \.self) { color in
                Toggle(color.title, isOn: Binding(
                    get: { tag.color == color },
                    set: { _ in setColor(color) }
                ))
            }
            Divider()
            Button("No Color") { setColor(nil) }
        }
        Button("Rename…", action: rename)
        Divider()
        Button("Delete Tag", role: .destructive, action: delete)
    }

    private func setColor(_ color: TagColor?) {
        let name = tag.name
        Task.detached(priority: .userInitiated) {
            MailboxCacheStore.shared.setTagColor(name, color: color)
        }
    }
}
