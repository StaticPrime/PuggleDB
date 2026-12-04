import AppKit
import PuggleDBKit
import SwiftUI

/// The bar along the top of a tool's tab: where it is (connection › database › item) with the tool's name, and the
/// tool's commands on the right.
struct ToolHeader<Trailing: View>: View {
    let connection: OpenConnection
    var database: String?
    var item: (symbol: String, name: String)?
    let tool: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(connection.profile.color), size: 8)
            Text(connection.name).font(.db(12)).foregroundStyle(database == nil && item == nil ? Theme.textPrimary : Theme.textSecondary)
            if let database {
                chevron
                Image(systemName: "cylinder").font(.system(size: 11)).foregroundStyle(Theme.accent)
                Text(database).font(.db(12)).foregroundStyle(item == nil ? Theme.textPrimary : Theme.textSecondary)
            }
            if let item {
                chevron
                Image(systemName: item.symbol).font(.system(size: 11)).foregroundStyle(Theme.accent)
                Text(item.name).font(.code(12, .semibold)).foregroundStyle(Theme.textPrimary)
            }
            Text(tool)
                .font(.db(10.5, .semibold))
                .foregroundStyle(Theme.accentText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Theme.accent.opacity(0.12)))
            if connection.isReadOnly {
                Label("Read-Only", systemImage: "lock.fill")
                    .font(.db(10.5))
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.bar)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
    }
}

/// A line under a tool's header saying what went wrong (or what was done), with a way to dismiss it.
struct NoticeBar: View {
    let text: String
    var isError = true
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? Theme.danger : Theme.success)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).lineLimit(3)
            Spacer()
            if let dismiss {
                IconButton(symbol: "xmark", help: "Dismiss", size: 20, iconSize: 9, action: dismiss)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background((isError ? Theme.danger : Theme.success).opacity(0.08))
    }
}

/// Asks one question in an alert over a window (or on its own when there's none), and says which button was clicked.
@MainActor
func ask(_ title: String, _ message: String, action: String, destructive: Bool = false, over window: NSWindow?) async -> Bool {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    let button = alert.addButton(withTitle: action)
    button.hasDestructiveAction = destructive
    alert.addButton(withTitle: "Cancel")
    return await CollectionTabModel.confirm(alert, over: window)
}

/// Asks for a line of text in an alert; nil when cancelled.
@MainActor
func askForText(_ title: String, _ message: String, value: String = "", placeholder: String = "", action: String, over window: NSWindow?) async -> String? {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    let field = NSTextField(string: value)
    field.placeholderString = placeholder
    field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
    alert.accessoryView = field
    alert.addButton(withTitle: action)
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    guard await CollectionTabModel.confirm(alert, over: window) else { return nil }
    return field.stringValue
}

/// Tells something in an alert over a window.
@MainActor
func tell(_ title: String, _ message: String, over window: NSWindow?) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
}

/// A readable sentence saying why something can't be done, as a `Result`'s failure.
nonisolated struct Problem: Error, Equatable, ExpressibleByStringInterpolation {
    let message: String

    init(stringLiteral value: String) {
        message = value
    }
}

extension Int64 {
    /// "12.4 MB", as the Finder writes sizes ("0 bytes" for nothing).
    var fileSize: String { self == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: self, countStyle: .file) }
}

/// A form's row: a label in a column of its own, right-aligned, so the fields beside it line up.
struct FieldRow<Content: View>: View {
    let label: String
    let width: CGFloat
    let content: Content

    init(_ label: String, width: CGFloat = 92, @ViewBuilder content: () -> Content) {
        self.label = label
        self.width = width
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: width, alignment: .trailing)
            content
        }
    }
}
