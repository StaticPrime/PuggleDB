import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Catalog area of a Redshift window: the explorer's tree and Find in Explorer, which the shared explorer shows and
/// searches with the Kit's `RedshiftExplorerTree`, and what the Details pane says of what the tree shows.
///
/// The Details pane reads a table's or view's facts with the Kit's `RedshiftCatalogReader.tableFacts` and keeps them for
/// the connection (`RedshiftCatalogDetailsCache`), so its columns and keys, and the table selected again, read nothing
/// more until the explorer's tree changes: each read is several queries, and a Serverless workgroup bills every one.
/// On Serverless it leaves SVV_TABLE_INFO out, since that view reads the compute nodes. The Properties rows say in
/// Redshift's words what a database, a schema, a column, a key, a notice and the cluster or workgroup are; a table's and
/// a view's are the shared ones, with Redshift's layout facts among them. The Notes section lists what Redshift warned
/// about, or wouldn't let PuggleDB read, while reading a table or view, and the Definition section its CREATE statement.
///
/// The area adds nothing to the menu bar or the context menus: Find in Explorer, Refresh, Count Rows and the shared
/// items cover what it shows.
extension RedshiftWindowController {
    /// What the area adds to the menu bar: nothing, since the shared Find in Explorer and Refresh cover it.
    static var redshiftCatalogMenuItems: [MenuBuilder.Extra] { [] }

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's. The area has none.
    func canPerformRedshiftCatalogCommand(_ action: Selector) -> Bool? { nil }

    /// Opens a node the area shows in a tool of its own; the area has none, so the shared explorer opens tables and views.
    func openRedshiftCatalogNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool { false }

    /// Adds the area's items to a node's context menu: none, since the shared items open, script, rename and drop what
    /// the tree shows.
    func addRedshiftCatalogItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {}

    /// The rows of the Details pane's Properties section for a selection, in Redshift's words and order; nil for the
    /// shared ones (a connection, a folder, a table or view, a routine, what other areas add).
    func redshiftCatalogProperties(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> [(String, String)]? {
        guard let node = selection.node, let kind = RedshiftExplorerKind(rawValue: node.kind) else { return nil }
        let facts = node.object.flatMap { RedshiftCatalogDetailsCache.of(connection).facts(of: $0) }
        switch kind {
        case .database:
            return RedshiftCatalogProperties.database(node, listed: node.database.flatMap { connection.database($0) })
        case .schema:
            return RedshiftCatalogProperties.schema(node)
        case .column:
            return RedshiftCatalogProperties.column(node, facts: facts)
        case .primaryKey, .uniqueKey, .foreignKey:
            return RedshiftCatalogProperties.key(node, kind: kind, facts: facts)
        case .notice:
            return [("Notice", node.values["notice"] ?? node.title)]
        case .cluster, .workgroup:
            return RedshiftCatalogProperties.deployment(connection.redshiftSession?.profile ?? connection.redshiftProfile, session: connection.redshiftSession)
        default:
            return nil
        }
    }

    /// Reads what the Details pane shows for a node in a table or view (the table or view, a column, a key, a folder of
    /// them): the object's facts, kept for the connection; nil for other nodes, which the pane reads as it does for
    /// every kind.
    func readRedshiftCatalogDetails(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) async throws
        -> RelationalTableDetails? {
        guard let node = selection.node, let object = node.object, let session = connection.redshiftSession else { return nil }
        let cache = RedshiftCatalogDetailsCache.of(connection)
        let key = RelationalDetailsModel.key(selection)
        if let kept = cache.kept(object, asking: key, revision: workspace.treeRevision) { return kept.details }
        let origin = (node.values["origin"] ?? node.values["schemaOrigin"]).flatMap(RedshiftObjectOrigin.init(rawValue:)) ?? .local
        // SVV_TABLE_INFO (rows, size, and the layout Redshift picked for AUTO) reads the compute nodes, which a Serverless
        // workgroup bills, so it's read on a provisioned cluster only; Count Rows counts the rows on request.
        let facts = try await RedshiftCatalogReader.tableFacts(of: object, origin: origin, includingTableInfo: !session.isServerless, session: session)
        cache.keep(facts, revision: workspace.treeRevision)
        return facts.details
    }

    /// Redshift's own sections of the Details pane for a table or view, once its facts are read: the notes Redshift sent
    /// while they were read, and the statement that makes it.
    func redshiftCatalogDetailsSections(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> AnyView? {
        guard let node = selection.node, case .object(let ref, _)? = node.target,
              let facts = RedshiftCatalogDetailsCache.of(connection).facts(of: ref), !facts.notes.isEmpty || facts.definition != nil else { return nil }
        return AnyView(RedshiftCatalogDetailsSections(notes: facts.notes, definition: facts.definition))
    }
}

// MARK: What the pane read

/// What the Details pane read about a connection's tables and views (`readRedshiftCatalogDetails`), kept so selecting one
/// again, or one of its columns or keys, reads nothing more: each read is several queries, and a Serverless workgroup
/// bills every one. It's forgotten when the explorer's tree changes (a refresh, a change PuggleDB made, a folder read),
/// and the pane reads the selection again when it asks for the one it just read, as it does after saving a description.
@MainActor
@Observable
final class RedshiftCatalogDetailsCache {
    private var read: [RelationalObjectRef: RedshiftTableFacts] = [:]
    /// The explorer tree's revision (`RelationalWorkspaceModel.treeRevision`) what's kept was read at.
    @ObservationIgnored private var revision: Int?
    /// The Details pane's key for the selection it last asked about.
    @ObservationIgnored private var lastAsked: String?

    /// The connection's cache.
    static func of(_ connection: RelationalOpenConnection) -> RedshiftCatalogDetailsCache {
        connection.areaState("redshiftCatalog.details") { RedshiftCatalogDetailsCache() }
    }

    /// The facts kept for an object, for the Details pane's rows and sections; nil when they aren't read.
    func facts(of object: RelationalObjectRef) -> RedshiftTableFacts? {
        read[object]
    }

    /// The facts kept for an object the pane asks about for a selection (`key`), unless the tree changed since they
    /// were read or the pane asks about the selection it just asked about.
    func kept(_ object: RelationalObjectRef, asking key: String, revision: Int) -> RedshiftTableFacts? {
        defer { lastAsked = key }
        if revision != self.revision {
            forget(at: revision)
            return nil
        }
        return key == lastAsked ? nil : read[object]
    }

    /// Keeps facts the pane read.
    func keep(_ facts: RedshiftTableFacts, revision: Int) {
        if revision != self.revision { forget(at: revision) }
        read[facts.ref] = facts
    }

    private func forget(at revision: Int) {
        if !read.isEmpty { read = [:] }
        self.revision = revision
    }
}

// MARK: Properties

/// The Details pane's Properties rows for the nodes the Catalog area has rows of its own for, from what the node holds
/// (what SHOW said of it when the tree read it) and the facts the pane read about its table.
@MainActor
enum RedshiftCatalogProperties {
    /// A database: what kind it is, who owns it, its isolation and whether the window's connection reached it.
    static func database(_ node: RelationalExplorerNode, listed: RelationalDatabase?) -> [(String, String)] {
        let values = node.values
        var rows = [("Database", node.database ?? node.title)]
        switch RedshiftObjectOrigin(rawValue: values["origin"] ?? "") ?? .local {
        case .local: rows.append(("Kind", "Local"))
        case .datashare: rows.append(("Kind", "Made from a datashare: its data is read where it’s shared from, and changed only if the datashare allows writes"))
        case .external: rows.append(("Kind", "A data catalog Redshift mounts: its tables are read from S3"))
        }
        if let owner = listed?.owner, !owner.isEmpty, owner != values["owner"] {
            rows.append(("Owner", owner))
        } else if let owner = values["owner"] {
            rows.append(("Owner", "User ID \(owner)"))
        }
        if let size = listed?.sizeBytes { rows.append(("Size", ByteCountFormatter.string(fromByteCount: size, countStyle: .file))) }
        if let isolation = values["isolation"] { rows.append(("Isolation", isolation)) }
        if values["current"] == "true" { rows.append(("Connection", "The window signed in to it")) }
        if let parameters = values["parameters"] { rows.append(("Parameters", parameters)) }
        if values["system"] == "true" { rows.append(("System", "Redshift’s own")) }
        return rows
    }

    /// A schema: local, external or from a datashare, what an external one maps, and who owns it.
    static func schema(_ node: RelationalExplorerNode) -> [(String, String)] {
        let values = node.values
        var rows = [("Schema", values["schema"] ?? node.title)]
        let source = values["sourceDatabase"]
        switch RedshiftObjectOrigin(rawValue: values["origin"] ?? "") ?? .local {
        case .local:
            rows.append(("Kind", "Local"))
        case .datashare:
            rows.append(("Kind", "From a datashare: what’s in it can be read, and changed only if the datashare allows writes"))
        case .external:
            rows.append(("Kind", source.map { "External: it maps the external database “\($0)”, whose tables are read from S3" } ?? "External"))
        }
        if let source, values["origin"] != RedshiftObjectOrigin.external.rawValue { rows.append(("Source database", source)) }
        if let owner = values["owner"] { rows.append(("Owner", "User ID \(owner)")) }
        if let options = values["options"] { rows.append(("Options", options)) }
        if values["system"] == "true" { rows.append(("System", "Redshift’s own")) }
        return rows
    }

    /// A column: its type, nulls, identity or default, and where it is in the table's layout (its encoding, the
    /// distribution key, the sort key). Nil when the node doesn't say its type, for the shared rows.
    static func column(_ node: RelationalExplorerNode, facts: RedshiftTableFacts?) -> [(String, String)]? {
        let values = node.values
        let read = facts?.column(named: values["name"] ?? node.title)
        guard let type = read?.column.type.name ?? values["type"] else { return nil }
        var rows = [("Type", type)]
        if let read { rows.append(("Position", read.column.position.formatted())) }
        let isNullable = read?.column.isNullable ?? (values["nullable"] != "false")
        rows.append(("Nulls", isNullable ? "Allowed" : "Not allowed"))
        if let identity = read.flatMap(identityText) ?? values["identity"] {
            rows.append(("Identity", identity))
        } else if let value = read?.column.defaultExpression ?? values["default"] {
            rows.append(("Default", value))
        }
        if let encoding = read?.encoding ?? values["encoding"] { rows.append(("Encoding", encoding)) }
        if read?.isDistributionKey ?? (values["distKey"] == "true") {
            rows.append(("Distribution key", "Rows with the same value are kept on the same slice"))
        }
        if let position = read?.sortKeyPosition ?? values["sortKey"].flatMap({ Int($0) }) {
            rows.append(("Sort key", "Column \(position) of the table’s sort key"))
        }
        if let collation = read?.column.collation ?? values["collation"] { rows.append(("Collation", collation)) }
        if read?.column.isPrimaryKey == true { rows.append(("Primary key", "Part of it")) }
        if let target = read?.column.references {
            rows.append(("References", "\(target.table.displayName) (\(target.columns.joined(separator: ", ")))"))
        }
        return rows
    }

    /// A primary, unique or foreign key: its columns, what a foreign key points at, and that Redshift doesn't check it.
    static func key(_ node: RelationalExplorerNode, kind: RedshiftExplorerKind, facts: RedshiftTableFacts?) -> [(String, String)] {
        let key = facts?.constraints.first { ScalarName.same($0.name, node.values["name"] ?? node.title) }
        let kindName = switch kind {
        case .primaryKey: "Primary key"
        case .uniqueKey: "Unique"
        default: "Foreign key"
        }
        var rows = [("Kind", kindName)]
        if let columns = key.map({ $0.columns.joined(separator: ", ") }) ?? node.detail, !columns.isEmpty { rows.append(("Columns", columns)) }
        if let target = key?.foreignKey {
            rows.append(("References", "\(target.table.displayName) (\(target.columns.joined(separator: ", ")))"))
        }
        rows.append(("Checked", "No: Redshift keeps it for the query planner, which counts on the rows matching it, and doesn’t check them"))
        if let definition = node.values["definition"] ?? key?.definition, !definition.isEmpty { rows.append(("Definition", definition)) }
        return rows
    }

    /// The cluster or workgroup the window signed in to, from the connection's profile: nothing is read for them.
    static func deployment(_ profile: RedshiftProfile?, session: (any RedshiftSession)?) -> [(String, String)]? {
        guard let profile else { return nil }
        var rows: [(String, String)] = []
        switch profile.deployment {
        case .provisioned:
            rows.append(("Deployment", "Provisioned cluster"))
            if !profile.effectiveClusterIdentifier.isEmpty { rows.append(("Cluster", profile.effectiveClusterIdentifier)) }
        case .serverless:
            rows.append(("Deployment", "Serverless workgroup"))
            if !profile.effectiveWorkgroupName.isEmpty { rows.append(("Workgroup", profile.effectiveWorkgroupName)) }
        }
        rows.append(("Endpoint", "\(profile.host):\(profile.port)"))
        if !profile.effectiveRegion.isEmpty { rows.append(("Region", profile.effectiveRegion)) }
        if !profile.effectiveAccountID.isEmpty { rows.append(("Account", profile.effectiveAccountID)) }
        if let session {
            rows.append(("Server", session.serverDescription))
            rows.append(("Signed in as", session.user))
        }
        if profile.deployment == .serverless {
            rows.append(("Billing", "Every query is billed, so PuggleDB reads only what you open, and keeps it until you refresh"))
        }
        return rows
    }

    /// A column's identity as Redshift writes it, with its seed and step.
    private static func identityText(_ column: RedshiftColumnFacts) -> String? {
        let seed = column.column.identitySeed ?? "1", step = column.column.identityIncrement ?? "1"
        return switch column.column.identity {
        case .always: "IDENTITY(\(seed), \(step))"
        case .byDefault: "GENERATED BY DEFAULT AS IDENTITY(\(seed), \(step))"
        default: nil
        }
    }
}

// MARK: Sections

/// The Details pane's Notes and Definition sections for a table or view: what Redshift warned about or wouldn't let
/// PuggleDB read while reading it, and the statement that makes it as Redshift writes it.
private struct RedshiftCatalogDetailsSections: View {
    let notes: [String]
    let definition: String?

    var body: some View {
        if !notes.isEmpty {
            RelationalDetailsSection(title: "Notes") {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                        Label {
                            Text(note).font(.db(11.5)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
        }
        if let definition {
            RelationalDetailsSection(title: "Definition") {
                Text(definition.trimmingCharacters(in: .whitespacesAndNewlines))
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
}
