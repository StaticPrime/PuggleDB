import AppKit
import PuggleDBKit
import SwiftUI

/// The bar along the top of a Redis tab: where it is (connection › database › item) with the tool's name, a Production
/// capsule and a Read-Only lock when they apply, and the tool's commands on the right. Every Redis tab starts with one,
/// as PostgreSQL's tools start with `PostgresToolHeader`.
struct RedisToolHeader<Trailing: View>: View {
    let connection: RedisOpenConnection
    /// The logical database, for a tab that works in one.
    var database: Int?
    /// What in the database it shows: a key, an index…
    var item: (symbol: String, name: String)?
    let tool: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(connection.color), size: 8)
            Text(connection.name)
                .font(.db(12))
                .foregroundStyle(database == nil && item == nil ? Theme.textPrimary : Theme.textSecondary)
                .lineLimit(1)
            if let database {
                chevron
                Image(systemName: "cylinder").font(.system(size: 11)).foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                Text("db\(database)").font(.db(12)).foregroundStyle(item == nil ? Theme.textPrimary : Theme.textSecondary)
            }
            if let item {
                chevron
                Image(systemName: item.symbol).font(.system(size: 11)).foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                Text(item.name).font(.code(12, .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
            }
            Text(tool)
                .font(.db(10.5, .semibold))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Theme.accent.opacity(0.12)))
            if connection.isProduction {
                RedisProductionCapsule()
            }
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
            .accessibilityHidden(true)
    }
}

extension RedisToolHeader where Trailing == EmptyView {
    init(connection: RedisOpenConnection, database: Int? = nil, item: (symbol: String, name: String)? = nil, tool: String) {
        self.init(connection: connection, database: database, item: item, tool: tool) { EmptyView() }
    }
}

/// "Production", in red: the connection is a production one, so every change is confirmed.
struct RedisProductionCapsule: View {
    var body: some View {
        Text("Production")
            .font(.db(10.5, .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Theme.connectionColor(.red) ?? Theme.danger))
            .help("A production connection: PuggleDB asks before every change, and bulk deletes are confirmed by typing the connection’s name.")
            .accessibilityLabel("Production connection")
    }
}

/// How much a change can lose, which decides how it's confirmed (`RedisWindowController.confirm`).
enum RedisChangeRisk {
    /// An edit: a value set, a key renamed, a time to live changed. Asked about only on production connections.
    case edit
    /// A deletion that can't be undone: a key, an element. Asked about on production connections, never on development
    /// ones, and on the others when Settings asks before deleting.
    case delete
    /// Many keys at once: Delete Keys Matching…, Flush Database…, an import that replaces keys. Always asked about;
    /// on production connections, by typing the connection's name.
    case bulk
}
