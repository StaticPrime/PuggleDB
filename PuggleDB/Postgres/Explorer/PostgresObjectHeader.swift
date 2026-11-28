import AppKit
import PuggleDBKit
import SwiftUI

/// The bar along the top of a PostgreSQL object's tab (its structure, its DDL), as `ToolHeader` is for MongoDB's tools:
/// where it is (connection › database › object) with the tab's name, and its commands on the right.
struct PostgresObjectHeader<Trailing: View>: View {
    let connection: PostgresOpenConnection
    var database: String?
    var item: (symbol: String, name: String)?
    let tool: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(connection.saved.color), size: 8)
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
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Theme.accent.opacity(0.12)))
                .fixedSize()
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
