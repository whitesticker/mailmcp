import AppKit
import SwiftUI

/// Single-line horizontally scrollable borderless `NSTextField` that never expands its intrinsic width
/// when typing long queries and never draws a heavy focus ring.
struct NonExpandingTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var focusToken: Int = 0
    var onSubmit: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onSubmit: onSubmit)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.lastFocusToken = focusToken
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        nsView.placeholderString = placeholder
        context.coordinator.onSubmit = onSubmit
        if focusToken != context.coordinator.lastFocusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        @Binding var text: String
        var onSubmit: (() -> Void)?
        var lastFocusToken: Int = 0

        init(text: Binding<String>, onSubmit: (() -> Void)?) {
            self._text = text
            self.onSubmit = onSubmit
        }

        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSTextField {
                text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                onSubmit?()
                return true
            }
            return false
        }
    }
}

/// Centered search input placed at the top of Panel 2 across Mailbox, Tag, Search, and Orders views.
struct UnifiedPanelSearchBar<Trailing: View>: View {
    @Binding var text: String
    let placeholder: String
    var focusToken: Int = 0
    var onSubmit: (() -> Void)? = nil
    var onClear: (() -> Void)? = nil
    @ViewBuilder let trailing: () -> Trailing

    init(
        text: Binding<String>,
        placeholder: String,
        focusToken: Int = 0,
        onSubmit: (() -> Void)? = nil,
        onClear: (() -> Void)? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self._text = text
        self.placeholder = placeholder
        self.focusToken = focusToken
        self.onSubmit = onSubmit
        self.onClear = onClear
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            NonExpandingTextField(
                text: $text,
                placeholder: placeholder,
                focusToken: focusToken,
                onSubmit: onSubmit
            )
            if !text.isEmpty {
                Button {
                    text = ""
                    onClear?()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search text")
            }
            trailing()
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.primary.opacity(0.1), lineWidth: 1))
    }
}

/// Keeps the NavigationSplitView toolbar split cleanly anchored when a detail view has no toolbar buttons.
struct EmptyDetailToolbarAnchor: ToolbarContent {
    var body: some ToolbarContent {
        if #available(macOS 26, *) {
            item.sharedBackgroundVisibility(.hidden)
        } else {
            item
        }
    }

    private var item: some ToolbarContent {
        ToolbarItem {
            Color.clear.frame(width: 1, height: 1)
        }
    }
}

/// Uniform capsule pill label used in Panel 2's pill row across Mailbox, Tag, Search, and Orders.
struct PanelFilterChipLabel: View {
    let title: String
    let icon: String
    let active: Bool
    var activeTint: Color = .accentColor

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(title)
                .font(.caption.weight(active ? .semibold : .regular))
                .lineLimit(1)
        }
        .foregroundStyle(active ? .white : .primary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(active ? activeTint : Color.secondary.opacity(0.14), in: Capsule())
    }
}

/// Toggleable capsule pill for Panel 2's pill row.
struct PanelFilterToggleChip: View {
    let title: String
    let icon: String
    @Binding var isOn: Bool
    var activeTint: Color = .accentColor

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            PanelFilterChipLabel(title: title, icon: icon, active: isOn, activeTint: activeTint)
        }
        .buttonStyle(.plain)
    }
}

/// Lightweight borderless dropdown label used in Panel 2's first (no-pill) filter row.
struct PanelDropdownLabel: View {
    let title: String
    let icon: String
    let active: Bool
    var activeTint: Color = .accentColor

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(title)
                .font(.caption.weight(active ? .semibold : .regular))
                .lineLimit(1)
        }
        .foregroundStyle(active ? activeTint : .primary)
    }
}
