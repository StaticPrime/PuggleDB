import AppKit
import PuggleDBKit
import SwiftUI

/// What SQLite adds to the shared explorer (Explorer area): the sidebar itself is the shared `RelationalExplorerController`
/// showing the dialect's `SQLiteExplorerTree` (`main`, `temp` and the attached databases, each with its tables, views,
/// virtual tables and their shadow tables, indexes, triggers and SQLite's own tables; badges say which tables are STRICT,
/// WITHOUT ROWID or virtual, and with which module), and its shared commands work as they do for every SQL kind.
///
/// SQLite's own items join the explorer's context menus (`RelationalExplorerKindSupport`): Attach Database… on the
/// connection and on `main`, Detach Database… on an attached database, and New Index… and New Trigger… on a table and on
/// the Indexes and Triggers folders (not on a virtual table, a shadow table or one of SQLite's own, which can't have
/// them). Each works on one database or table, so with several rows selected the menu has only the shared items. The
/// Details pane adds the statement that makes the selected table, view, index or trigger, as SQLite keeps it. SQLite
/// keeps no descriptions, so the pane has no Description section.
extension SQLiteWindowController: RelationalExplorerKindSupport {
    /// Whether one of the area's commands can run now; nil for a command that isn't the area's. A database (`main`,
    /// `temp` or an attached one) can't be renamed: an attached one is detached and attached again under another name.
    func canPerformSQLiteExplorerCommand(_ action: Selector) -> Bool? {
        guard action == #selector(renameTable(_:)), let node = workspace.treeSelection?.node,
              node.kind == SQLiteExplorerKind.database.rawValue else { return nil }
        return false
    }

    // MARK: RelationalExplorerKindSupport

    var explorerEditsDescriptions: Bool { true }

    func openExplorerNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool { false }

    func explorerDetailsSections(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> AnyView? {
        guard let text = SQLiteExplorerDetailsModel.of(workspace).definition(for: selection) else { return nil }
        return AnyView(SQLiteDefinitionSection(text: text))
    }

    /// Reads a table's or view's details for the pane (keeping its CREATE statement for the Definition section), and an
    /// index's or trigger's statement from the database's schema; the pane reads the rest as it does for every kind.
    func readExplorerDetails(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) async throws -> RelationalTableDetails? {
        let model = SQLiteExplorerDetailsModel.of(workspace)
        let key = RelationalDetailsModel.key(selection)
        model.keep(nil, for: key)
        guard let node = selection.node, let session = connection.session else { return nil }
        switch SQLiteExplorerKind(rawValue: node.kind) {
        case .table?, .view?:
            guard let object = node.object else { return nil }
            let details = try await session.dialect.catalog.details(of: object, session: session)
            model.keep(details.definition, for: key)
            return details
        case .index?, .trigger?:
            guard let database = node.database, let name = node.values["name"] else { return nil }
            let sql = "SELECT sql FROM " + session.dialect.quoteIdentifier(database) + ".sqlite_schema WHERE type = ?1 AND name = ?2"
            let rows = try await session.query(sql, parameters: [RelationalParameter(value: node.kind), RelationalParameter(value: name)], in: database).rows
            model.keep(rows.first?.first ?? nil, for: key)
            return nil
        default:
            return nil
        }
    }

    func addExplorerItems(for selection: RelationalTreeSelection, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard workspace.treeSelections.count <= 1 else { return }
        guard let node = selection.node else {
            menu.command("Attach Database…", #selector(attachSQLiteDatabase(_:)), symbol: "link", in: .create)
            return
        }
        switch SQLiteExplorerKind(rawValue: node.kind) {
        case .database?:
            if let name = node.database, !SQLiteAttaching.builtInNames.contains(name.lowercased()) {
                menu.command("Detach Database…", #selector(detachSQLiteDatabase(_:)), symbol: "minus.circle", in: .remove)
            } else {
                menu.command("Attach Database…", #selector(attachSQLiteDatabase(_:)), symbol: "link", in: .create)
            }
            menu.command("Database Properties", #selector(showDatabaseProperties(_:)), symbol: SQLiteToolKind.properties.symbol, in: .manage)
            menu.command("Database Settings", #selector(showServerSettings(_:)), symbol: SQLiteToolKind.settings.symbol, in: .manage)
            menu.command("Maintenance", #selector(showSQLiteMaintenance(_:)), symbol: SQLiteToolKind.maintenance.symbol, in: .manage)
            menu.command("Back Up Database…", #selector(backUpDatabase(_:)), symbol: "externaldrive", in: .manage)
        case .table?:
            let traits = SQLiteExplorerTree.traits(of: node)
            guard traits.isDisjoint(with: [.virtual, .shadow, .system]) else { return }
            menu.command("New Index…", #selector(newObject(_:)), symbol: "plus", in: .create, representedObject: "index")
            menu.command("New Trigger…", #selector(newObject(_:)), symbol: "plus", in: .create, representedObject: "trigger")
            menu.command("Check Table…", #selector(checkTables(_:)), symbol: "checkmark.shield", in: .manage)
            menu.command("Analyze Table…", #selector(analyzeTables(_:)), symbol: "chart.bar", in: .manage)
            menu.command("Rebuild Indexes…", #selector(rebuildIndexes(_:)), symbol: "arrow.triangle.2.circlepath", in: .manage)
        case .indexes?:
            menu.command("New Index…", #selector(newObject(_:)), symbol: "plus", in: .create, representedObject: "index")
        case .triggers?:
            menu.command("New Trigger…", #selector(newObject(_:)), symbol: "plus", in: .create, representedObject: "trigger")
        default:
            break
        }
    }
}

/// SQLite empties several tables in one transaction whose foreign keys are checked as it commits (the dialect's
/// `truncate`), so tables foreign keys point at from others among them are emptied like any others.
nonisolated extension SQLiteDialect: RelationalLinkedTruncating {
    func truncateLinked(_ tables: [RelationalObjectRef], options: Set<String>, pointedAtFromElsewhere: Bool) -> (statements: [String], note: String?)? {
        (truncate(tables, options: options), nil)
    }

    /// SQLite has no TRUNCATE and no server: its DELETE fails only on rows that still refer to the rows it deletes,
    /// and then the whole change rolls back.
    func truncateStoppedSentence(listing keys: String, one: Bool) -> String? {
        "Foreign keys point at \(one ? "it" : "them") from " + keys + ", so while rows there refer to \(one ? "its" : "their") rows, SQLite won’t delete "
            + "those, and nothing is emptied. Deleting the rows that refer to \(one ? "it" : "them"), or dropping those keys first, gets around it."
    }
}

/// What the Details pane read for the selection in a SQLite window: the statement that makes it.
@MainActor
@Observable
final class SQLiteExplorerDetailsModel {
    private var key: String?
    private var definition: String?

    /// The window's model.
    static func of(_ workspace: RelationalWorkspaceModel) -> SQLiteExplorerDetailsModel {
        workspace.areaState("sqlite.explorer.details") { SQLiteExplorerDetailsModel() }
    }

    func keep(_ definition: String?, for key: String) {
        self.key = key
        self.definition = definition
    }

    /// The selection's statement; nil until it's read, or when it has none.
    func definition(for selection: RelationalTreeSelection) -> String? {
        key == RelationalDetailsModel.key(selection) ? definition : nil
    }
}

/// The Details pane's Definition section: a statement as SQLite keeps it.
private struct SQLiteDefinitionSection: View {
    let text: String

    var body: some View {
        RelationalDetailsSection(title: "Definition") {
            Text(text)
                .font(.code(11))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .lineLimit(40)
                .fixedSize(horizontal: false, vertical: true)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
        }
    }
}
