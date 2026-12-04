import AppKit
import PuggleDBKit
import SwiftUI

/// What the shared tool chrome shows about a connection: its name and color, whether it’s read-only, and whether it’s
/// a production server. Every SQL kind’s open connection conforms.
@MainActor
protocol RelationalConnectionDisplay: AnyObject {
    /// The name the window and the explorer show.
    var name: String { get }
    /// The color the person gave it, for its dot.
    var displayColor: ConnectionColor? { get }
    var isReadOnly: Bool { get }
    /// A production server: the header says so, and changes are confirmed first.
    var isProduction: Bool { get }
}

extension RelationalConnectionDisplay {
    var isProduction: Bool { false }
}

/// The bar along the top of a SQL tool’s or object’s tab, as `ToolHeader` is in a MongoDB window: where it is
/// (connection › database › object) with the tool’s name, whether the connection is a production one (the one place the
/// window says it) or read-only, and the tool’s commands on the right.
struct RelationalToolHeader<Trailing: View>: View {
    let connection: any RelationalConnectionDisplay
    var database: String?
    var item: (symbol: String, name: String)?
    let tool: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(connection.displayColor), size: 8)
            Text(connection.name).font(.db(12)).foregroundStyle(database == nil && item == nil ? Theme.textPrimary : Theme.textSecondary)
                .lineLimit(1)
            if let database {
                chevron
                Image(systemName: "cylinder").font(.system(size: 11)).foregroundStyle(Theme.accent)
                Text(database).font(.db(12)).foregroundStyle(item == nil ? Theme.textPrimary : Theme.textSecondary).lineLimit(1)
            }
            if let item {
                chevron
                Image(systemName: item.symbol).font(.system(size: 11)).foregroundStyle(Theme.accent)
                Text(item.name).font(.code(12, .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
            }
            Text(tool)
                .font(.db(10.5, .semibold))
                .foregroundStyle(Theme.accentText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Theme.accent.opacity(0.12)))
                .fixedSize()
            if connection.isProduction {
                ProductionCapsule(help: "A production server: changes are confirmed before they’re made")
            }
            if connection.isReadOnly {
                Label("Read-Only", systemImage: "lock.fill")
                    .font(.db(10.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize()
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

/// A thin bar under a tool’s header with its filters and the commands for what’s selected.
struct RelationalToolFilterBar<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 10) {
            content()
        }
        .toggleStyle(.checkbox)
        .font(.db(12))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.bar)
    }
}

/// The bar at the bottom of a tool’s tab: what it shows, in a few words.
struct RelationalStatusBar<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 8) {
            content()
        }
        .font(.db(11.5))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Theme.bar)
    }
}

/// A search field for a tool’s filter bar.
struct RelationalSearchField: View {
    @Binding var text: String
    var placeholder = "Search"
    var width: CGFloat = 180

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
            TextField(placeholder, text: $text).textFieldStyle(.plain).font(.db(12))
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.textTertiary)
                    .help("Clear the search")
                    .accessibilityLabel("Clear the search")
            }
        }
        .padding(.horizontal, 7)
        .frame(width: width, height: 22)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
    }
}

/// A small capsule with a word in it: a role’s attribute, a setting’s “Restart needed”.
struct RelationalBadge: View {
    let text: String
    var color: Color = Theme.accentText
    var symbol: String?

    var body: some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).font(.system(size: 8, weight: .semibold)) }
            Text(text)
        }
        .font(.db(10.5, .medium))
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Capsule().fill(color.opacity(0.13)))
        .fixedSize()
    }
}
