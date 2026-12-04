import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The inspector's Details pane (Explorer area): what the explorer has selected. A connection shows its server; a
/// database its state, owner and size; a table or view its kind, rows (counted exactly on request), sizes, keys and the
/// kind's own facts; a column, index, key or trigger what defines it; a routine its arguments and result. Below that,
/// its description (the kind's comment, SQL Server's `MS_Description`), editable, with the SQL shown before it's
/// saved; the kind's own sections (`RelationalExplorerKindSupport`); and what it uses and what uses it, one level each,
/// saying that references in dynamic SQL aren't found, with Show All… for the whole tree. Several rows selected show
/// how many.
struct RelationalDetailsPane: View {
    let workspace: RelationalWorkspaceModel
    /// The window, for its commands (reveal, Show Dependencies) and the kind's sections.
    weak var window: RelationalWindowController?

    init(workspace: RelationalWorkspaceModel, window: RelationalWindowController? = nil) {
        self.workspace = workspace
        self.window = window
    }

    var body: some View {
        let selections = workspace.treeSelections
        if selections.count > 1 {
            RelationalDetailsSeveral(selections: selections)
        } else if let selection = workspace.treeSelection, let connection = workspace.connection(selection.connectionID) {
            RelationalDetailsContent(selection: selection, connection: connection,
                                     model: workspace.areaState("explorer.details") { RelationalDetailsModel() }, window: window)
                .id(RelationalDetailsModel.key(selection))
        } else {
            EmptyStateView(symbol: "info.circle", title: "No Selection", message: "Select something in the sidebar to see its details here.")
        }
    }
}

/// What the Details pane has read about its selection: a table's details, what it depends on, an exact row count, and
/// the description being edited. Kept for the window (`areaState("explorer.details")`), read again when the selection
/// changes.
@Observable
final class RelationalDetailsModel {
    /// The selection the rest is for.
    private(set) var key = ""
    private(set) var details: RelationalTableDetails?
    private(set) var detailsError: String?
    private(set) var schema: RelationalSchema?
    private(set) var dependencies: RelationalDependencies?
    private(set) var dependenciesError: String?
    private(set) var isLoading = false
    private(set) var exactCount: Int64?
    private(set) var countError: String?
    private(set) var isCounting = false
    /// The description as it's being edited, and as it was read.
    var description = ""
    private(set) var savedDescription: String?

    /// A selection's key: its connection and node.
    static func key(_ selection: RelationalTreeSelection) -> String {
        selection.connectionID.rawValue.uuidString + "\u{1F}" + (selection.node?.id ?? "")
    }

    /// Reads what the pane shows for a selection, unless it's read already (`force` reads it again), with what the kind's
    /// window reads for its own rows and sections.
    func load(_ selection: RelationalTreeSelection, connection: RelationalOpenConnection, kind: (any RelationalExplorerKindSupport)? = nil,
              force: Bool = false) async {
        let key = Self.key(selection)
        if key == self.key, !force { return }
        if key != self.key {
            details = nil
            detailsError = nil
            schema = nil
            dependencies = nil
            dependenciesError = nil
            exactCount = nil
            countError = nil
            savedDescription = nil
            description = ""
        }
        self.key = key
        guard let node = selection.node, let session = connection.session else { return }
        isLoading = true
        defer { if self.key == key { isLoading = false } }
        let dialect = session.dialect
        do {
            var read = try await kind?.readExplorerDetails(for: selection, connection: connection)
            guard self.key == key else { return }
            if read == nil, let object = node.object { read = try await dialect.catalog.details(of: object, session: session) }
            guard self.key == key else { return }
            if let read {
                details = read
                detailsError = nil
            }
        } catch is CancellationError {
            return
        } catch {
            guard self.key == key else { return }
            if connection.noteFailure(error) { return }
            detailsError = OpenConnection.message(error)
        }
        if case .schema(let database, let name)? = node.target {
            let schemas = try? await dialect.catalog.schemas(in: database, session: session)
            guard self.key == key else { return }
            schema = schemas?.first { $0.name == name }
        }
        savedDescription = Self.comment(of: node, details: details, schema: schema)
        description = savedDescription ?? ""
        if let target = node.target, Self.hasDependencies(node), let scripting = dialect as? any RelationalScripting {
            do {
                let found = try await scripting.dependencies(of: target, session: session)
                guard self.key == key else { return }
                dependencies = found
                dependenciesError = nil
            } catch is CancellationError {
                return
            } catch {
                guard self.key == key else { return }
                dependenciesError = OpenConnection.message(error)
            }
        }
    }

    /// Counts a table's rows exactly (Count Rows), within half a minute.
    func countRows(of object: RelationalObjectRef, connection: RelationalOpenConnection) async {
        guard let session = connection.session else { return }
        let key = self.key
        isCounting = true
        defer { isCounting = false }
        do {
            let count = try await session.dialect.catalog.exactRowCount(of: object, session: session, timeout: .seconds(30))
            guard self.key == key else { return }
            exactCount = count
            countError = nil
        } catch {
            guard self.key == key else { return }
            countError = OpenConnection.message(error)
        }
    }

    /// Whether a node's dependencies are worth reading: an object, a routine, a type… (not a database, a column or a
    /// login).
    static func hasDependencies(_ node: RelationalExplorerNode) -> Bool {
        guard let target = node.target, target.database != nil else { return false }
        if case .other(let kind, _, _, _, _) = target { return !["database", "column", "user", "databaseRole", "schema"].contains(kind) }
        if case .schema = target { return false }
        return true
    }

    /// The target a node's description is kept on: its own, or for a column (whose node may not carry one) the column of
    /// its table.
    static func commentTarget(of node: RelationalExplorerNode) -> RelationalDefinitionTarget? {
        if let target = node.target {
            if case .other(_, nil, _, _, nil) = target { return nil }
            return target
        }
        if node.kind == RelationalExplorerKinds.column, let object = node.object {
            return .other(kind: RelationalExplorerKinds.column, database: object.database, schema: object.schema, name: node.title, parent: object)
        }
        return nil
    }

    /// A node's description as the catalog read it; nil when it isn't known.
    static func comment(of node: RelationalExplorerNode, details: RelationalTableDetails?, schema: RelationalSchema?) -> String? {
        switch node.target {
        case .object(let ref, _)?:
            return details?.object.ref == ref ? details?.object.comment ?? "" : nil
        case .routine(let routine)?:
            return routine.comment ?? ""
        case .schema?:
            return schema.map { $0.comment ?? "" }
        case .index(_, let name)?:
            return details?.indexes.first { $0.name == name }.map { $0.comment ?? "" }
        case .trigger(_, let name)?:
            return details?.triggers.first { $0.name == name }.map { $0.comment ?? "" }
        case .other(let kind, _, _, let name, _)?:
            if kind == RelationalExplorerKinds.column { return details?.columns.first { $0.name == name }.map { $0.comment ?? "" } }
            if RelationalExplorerKinds.constraintKinds.contains(kind) { return details?.constraints.first { $0.name == name }.map { $0.comment ?? "" } }
            return nil
        case nil:
            guard node.kind == RelationalExplorerKinds.column else { return nil }
            return details?.columns.first { $0.name == node.title }.map { $0.comment ?? "" }
        }
    }
}

// MARK: The pane's content

private struct RelationalDetailsContent: View {
    let selection: RelationalTreeSelection
    let connection: RelationalOpenConnection
    @Bindable var model: RelationalDetailsModel
    weak var window: RelationalWindowController?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                RelationalDetailsSection(title: "Properties") {
                    RelationalPropertyGrid(rows: properties)
                    if let object = countableObject {
                        countRow(object)
                    }
                }
                if let node = selection.node {
                    if (window as? any RelationalExplorerKindSupport)?.explorerEditsDescriptions != true {
                        descriptionSection(node)
                    }
                    if let kind = window as? any RelationalExplorerKindSupport, let sections = kind.explorerDetailsSections(for: selection, connection: connection) {
                        sections
                    }
                    if RelationalDetailsModel.hasDependencies(node), connection.dialect is any RelationalScripting {
                        dependenciesSection(node)
                    }
                } else if let kind = window as? any RelationalExplorerKindSupport,
                          let sections = kind.explorerDetailsSections(for: selection, connection: connection) {
                    sections
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: RelationalDetailsModel.key(selection)) {
            await model.load(selection, connection: connection, kind: kindSupport)
        }
    }

    /// The window, as what its kind adds to the pane.
    private var kindSupport: (any RelationalExplorerKindSupport)? { window as? any RelationalExplorerKindSupport }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if let node = selection.node {
                    Image(systemName: node.symbol).foregroundStyle(node.isFolder ? Theme.textSecondary : Theme.accent).accessibilityHidden(true)
                } else {
                    ColorDot(color: Theme.connectionColor(connection.color), size: 9)
                }
                Text(selection.node?.title ?? connection.name)
                    .font(.db(15, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if model.isLoading { ProgressView().controlSize(.small) }
            }
            Text(subtitle).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if let badges = selection.node?.badges, !badges.isEmpty {
                HStack(spacing: 4) {
                    ForEach(badges, id: \.self) { badge in
                        RelationalBadge(text: badge.text, color: Color(nsColor: RelationalExplorerBadgeView.color(badge.style)))
                    }
                }
            }
        }
    }

    private var subtitle: String {
        guard let node = selection.node else { return connection.kind.displayName }
        var parts = [node.isFolder ? "Folder" : RelationalExplorerNames.kindName(of: node)]
        if let object = node.object, node.target?.objectRef != object { parts.append("of " + object.displayName) }
        if let database = node.database, node.kind != RelationalExplorerKinds.database { parts.append("in " + database) }
        parts.append("on " + connection.name)
        return parts.joined(separator: " ")
    }

    // MARK: Properties

    private var properties: [(String, String)] {
        if let rows = kindSupport?.explorerProperties(for: selection, connection: connection) { return rows }
        guard let node = selection.node else { return connectionProperties }
        if node.kind == RelationalExplorerKinds.database, let name = node.database { return databaseProperties(name) }
        if node.isFolder {
            let count = connection.explorerChildren[node.id]?.count
            return [("Holds", count.map { $0 == 1 ? "1 item" : "\($0.formatted()) items" } ?? "Not read yet")] + detailRow(node)
        }
        if let details = model.details {
            switch node.target {
            case .object(let ref, _)? where ref == details.object.ref:
                return objectProperties(details)
            case .index(_, let name)?:
                if let index = details.indexes.first(where: { $0.name == name }) { return indexProperties(index) }
            case .trigger(_, let name)?:
                if let trigger = details.triggers.first(where: { $0.name == name }) { return triggerProperties(trigger) }
            case .other(let kind, _, _, let name, _)? where RelationalExplorerKinds.constraintKinds.contains(kind):
                if let constraint = details.constraints.first(where: { $0.name == name }) { return constraintProperties(constraint) }
            default:
                break
            }
            if node.kind == RelationalExplorerKinds.column, let column = details.columns.first(where: { $0.name == (node.target?.name ?? node.title) }) {
                return columnProperties(column)
            }
        }
        if let error = model.detailsError { return [("Couldn’t read", error)] }
        switch node.target {
        case .routine(let routine)?:
            return routineProperties(routine)
        case .schema(_, let name)?:
            var rows = [("Schema", name)]
            if let schema = model.schema {
                if !schema.owner.isEmpty { rows.append(("Owner", schema.owner)) }
                if schema.isSystem { rows.append(("System", "The system’s own")) }
            }
            return rows
        default:
            var rows = [("Kind", RelationalExplorerNames.kindName(of: node))]
            if let database = node.database { rows.append(("Database", database)) }
            if case .other(_, _, let schema?, _, let parent)? = node.target {
                rows.append(parent.map { ("Belongs to", $0.displayName) } ?? ("Schema", schema))
            }
            return rows + detailRow(node)
        }
    }

    private func detailRow(_ node: RelationalExplorerNode) -> [(String, String)] {
        guard let detail = node.detail, !detail.isEmpty else { return [] }
        return [("Detail", detail)]
    }

    private var connectionProperties: [(String, String)] {
        var rows = [("Server", connection.serverDescription)]
        if let session = connection.session { rows.append(("Signed in as", session.user)) }
        rows.append(("Address", connection.saved.serverDescription))
        if connection.isProduction { rows.append(("Environment", "Production: every change is confirmed")) }
        if connection.isDevelopment { rows.append(("Environment", "Development")) }
        if connection.isReadOnly { rows.append(("Read-only", "PuggleDB changes nothing on it")) }
        if let databases = connection.databases { rows.append(("Databases", databases.count.formatted())) }
        if case .failed(let message) = connection.state { rows.append(("Not connected", message)) }
        return rows
    }

    private func databaseProperties(_ name: String) -> [(String, String)] {
        guard let database = connection.database(name) else { return [("Database", name)] }
        var rows: [(String, String)] = []
        if !database.state.isEmpty { rows.append(("State", database.state.capitalized)) }
        if !database.owner.isEmpty { rows.append(("Owner", database.owner)) }
        if let size = database.sizeBytes { rows.append(("Size", ByteCountFormatter.string(fromByteCount: size, countStyle: .file))) }
        if database.isSystem { rows.append(("System", "The server’s own")) }
        if !database.allowsConnections {
            rows.append(("Unavailable", "It doesn’t take connections now\(database.state.isEmpty ? "" : " (\(database.state.lowercased()))"), so what’s in it can’t be read."))
        }
        return rows
    }

    private func objectProperties(_ details: RelationalTableDetails) -> [(String, String)] {
        let object = details.object
        var rows = [("Kind", ([object.kind.displayName] + Self.traitWords(object.traits)).joined(separator: ", "))]
        if !object.owner.isEmpty { rows.append(("Owner", object.owner)) }
        if object.kind.hasRows, object.kind != .view, object.estimatedRows >= 0 { rows.append(("Rows", "About \(object.estimatedRows.formatted())")) }
        if let size = details.tableSize { rows.append(("Data", ByteCountFormatter.string(fromByteCount: size, countStyle: .file))) }
        if let size = details.indexesSize { rows.append(("Indexes", ByteCountFormatter.string(fromByteCount: size, countStyle: .file))) }
        rows.append(("Columns", details.columns.count.formatted()))
        if let key = details.constraints.first(where: { $0.kind == .primaryKey }) { rows.append(("Primary key", key.columns.joined(separator: ", "))) }
        let foreignKeys = details.constraints.filter { $0.kind == .foreignKey }.count
        if foreignKeys > 0 { rows.append(("Foreign keys", foreignKeys.formatted())) }
        if !details.referencedBy.isEmpty {
            rows.append(("Referenced by", RelationalExplorerNames.list(details.referencedBy.map(\.table.displayName))))
        }
        if !details.indexes.isEmpty { rows.append(("Index count", details.indexes.count.formatted())) }
        if !details.triggers.isEmpty { rows.append(("Triggers", details.triggers.map(\.name).joined(separator: ", "))) }
        if let history = details.historyTable { rows.append(("History table", history.displayName)) }
        for key in details.properties.keys.sorted() { rows.append((key, details.properties[key] ?? "")) }
        return rows
    }

    private func columnProperties(_ column: RelationalColumnInfo) -> [(String, String)] {
        var rows = [("Type", column.type.name), ("Position", column.position.formatted()), ("Nulls", column.isNullable ? "Allowed" : "Not allowed")]
        if let expression = column.defaultExpression {
            rows.append(("Default", expression + (column.defaultConstraintName.map { " (\($0))" } ?? "")))
        }
        if column.identity != .none {
            rows.append(("Identity", "Starts at \(column.identitySeed ?? "1"), steps by \(column.identityIncrement ?? "1")"))
        }
        if let expression = column.computedExpression { rows.append(("Computed", expression + (column.isPersisted ? " (stored)" : ""))) }
        if let collation = column.collation { rows.append(("Collation", collation)) }
        if column.isPrimaryKey { rows.append(("Primary key", "Part of it")) }
        if let target = column.references { rows.append(("References", "\(target.table.displayName) (\(target.columns.joined(separator: ", ")))")) }
        var flags: [String] = []
        if column.isRowVersion { flags.append("row version") }
        if column.isGeneratedAlways { flags.append("filled by the server") }
        if column.isHidden { flags.append("hidden") }
        if column.isSparse { flags.append("sparse") }
        if !flags.isEmpty { rows.append(("Also", flags.joined(separator: ", "))) }
        return rows
    }

    private func indexProperties(_ index: RelationalIndex) -> [(String, String)] {
        var rows: [(String, String)] = []
        if !index.method.isEmpty { rows.append(("Kind", index.method.capitalized)) }
        rows.append(("Keys", index.keys.map { $0.column + ($0.isDescending ? " DESC" : "") }.joined(separator: ", ")))
        if !index.includedColumns.isEmpty { rows.append(("Included", index.includedColumns.joined(separator: ", "))) }
        var traits: [String] = []
        if index.isPrimary { traits.append("primary key") } else if index.isUnique { traits.append("unique") }
        if index.isClustered { traits.append("clustered") }
        if !traits.isEmpty { rows.append(("Is", traits.joined(separator: ", "))) }
        if let predicate = index.predicate { rows.append(("Filter", predicate)) }
        if let constraint = index.constraint { rows.append(("Enforces", constraint)) }
        if let size = index.size { rows.append(("Size", ByteCountFormatter.string(fromByteCount: size, countStyle: .file))) }
        if let scans = index.scans { rows.append(("Reads", scans.formatted())) }
        if !index.isValid { rows.append(("State", "Disabled: queries don’t use it until it’s rebuilt")) }
        return rows
    }

    private func constraintProperties(_ constraint: RelationalConstraint) -> [(String, String)] {
        let kinds: [RelationalConstraint.Kind: String] = [.primaryKey: "Primary key", .unique: "Unique", .foreignKey: "Foreign key", .check: "Check",
                                                          .exclusion: "Exclusion", .notNull: "Not null", .default: "Default"]
        var rows = [("Kind", kinds[constraint.kind] ?? constraint.kind.rawValue)]
        if !constraint.columns.isEmpty { rows.append(("Columns", constraint.columns.joined(separator: ", "))) }
        if let target = constraint.foreignKey {
            rows.append(("References", "\(target.table.displayName) (\(target.columns.joined(separator: ", ")))"))
            if let action = constraint.onDelete, action != .noAction { rows.append(("On delete", action.rawValue)) }
            if let action = constraint.onUpdate, action != .noAction { rows.append(("On update", action.rawValue)) }
        }
        if !constraint.definition.isEmpty, constraint.kind == .check || constraint.kind == .default { rows.append(("Definition", constraint.definition)) }
        if !constraint.isEnabled { rows.append(("State", "Disabled: rows aren’t checked")) } else if !constraint.isTrusted {
            rows.append(("State", "Not trusted: rows already there weren’t checked"))
        }
        if let index = constraint.index { rows.append(("Index", index)) }
        return rows
    }

    private func triggerProperties(_ trigger: RelationalTrigger) -> [(String, String)] {
        var rows: [(String, String)] = []
        if !trigger.timing.isEmpty { rows.append(("Fires", trigger.timing.capitalized + (trigger.events.isEmpty ? "" : " " + trigger.events.joined(separator: ", ")))) }
        if let function = trigger.function { rows.append(("Runs", function)) }
        rows.append(("State", trigger.isEnabled ? "Enabled" : "Disabled"))
        return rows
    }

    private func routineProperties(_ routine: RelationalRoutine) -> [(String, String)] {
        let kinds: [RelationalRoutine.Kind: String] = [.function: "Scalar function", .tableFunction: "Table-valued function", .procedure: "Stored procedure",
                                                       .aggregate: "Aggregate", .window: "Window function"]
        var rows = [("Kind", kinds[routine.kind] ?? routine.kind.rawValue), ("Schema", routine.schema)]
        rows.append(("Arguments", routine.arguments.isEmpty ? "None" : routine.arguments))
        if !routine.result.isEmpty { rows.append(("Returns", routine.result)) }
        if !routine.language.isEmpty { rows.append(("Language", routine.language)) }
        return rows
    }

    /// A table's traits in words: "system-versioned", "memory-optimized".
    static func traitWords(_ traits: RelationalObjectTraits) -> [String] {
        let words: [(RelationalObjectTraits, String)] = [(.temporal, "system-versioned"), (.historyTable, "history"), (.ledger, "ledger"),
                                                         (.graphNode, "graph node"), (.graphEdge, "graph edge"), (.memoryOptimized, "memory-optimized"),
                                                         (.fileTable, "FileTable"), (.external, "external"), (.partitioned, "partitioned"),
                                                         (.encryptedModule, "encrypted"), (.system, "system")]
        return words.filter { traits.contains($0.0) }.map(\.1)
    }

    // MARK: Counting rows

    private var countableObject: RelationalObjectRef? {
        guard let node = selection.node, node.opensAsTable, let object = node.object, case .object(_, let kind)? = node.target, kind != .view else { return nil }
        return object
    }

    private func countRow(_ object: RelationalObjectRef) -> some View {
        HStack(spacing: 8) {
            if let count = model.exactCount {
                Text("Exactly \(count.formatted()) \(count == 1 ? "row" : "rows")").font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
            } else if let error = model.countError {
                Text(error).font(.db(11)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if model.isCounting { ProgressView().controlSize(.small) }
            Button("Count Rows") { Task { await model.countRows(of: object, connection: connection) } }
                .controlSize(.small)
                .disabled(model.isCounting || connection.session == nil)
                .help("Count every row now, rather than the server’s estimate")
        }
        .padding(.top, 2)
    }

    // MARK: Description

    @ViewBuilder
    private func descriptionSection(_ node: RelationalExplorerNode) -> some View {
        if let target = RelationalDetailsModel.commentTarget(of: node), model.savedDescription != nil {
            RelationalDetailsSection(title: "Description") {
                TextEditor(text: $model.description)
                    .font(.db(12))
                    .frame(minHeight: 54, maxHeight: 120)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                    .disabled(connection.isReadOnly || connection.session == nil)
                    .accessibilityLabel("Description")
                if model.description != (model.savedDescription ?? "") {
                    HStack {
                        Spacer()
                        Button("Revert") { model.description = model.savedDescription ?? "" }
                            .controlSize(.small)
                        Button("Review SQL…") { reviewDescription(target, node: node) }
                            .controlSize(.small)
                            .keyboardShortcut(.defaultAction)
                            .disabled(connection.isReadOnly || connection.session == nil)
                    }
                } else if connection.isReadOnly {
                    Text("The connection is read-only.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    /// The SQL that saves the description, to review and run; the pane reads it back afterwards.
    private func reviewDescription(_ target: RelationalDefinitionTarget, node: RelationalExplorerNode) {
        guard let dialect = connection.dialect, let runner = RelationalExplorerChangeRunner(connection) else { return }
        let text = model.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let database = target.database ?? node.database ?? connection.initialDatabase
        let state = RelationalChangeState(
            title: text.isEmpty ? "Remove the description of “\(node.title)”" : "Save the description of “\(node.title)”",
            message: text.isEmpty ? "Its description is removed." : "It’s kept with \(RelationalExplorerNames.kindName(of: node).lowercased()) in \(database).",
            actionTitle: "Save", connection: runner,
            change: RelationalChange(dialectStatements: dialect.setComment(text, on: target), mode: .together, database: database, dialect: dialect))
        state.onDone = { [model, selection, connection, weak window] in
            Task { await model.load(selection, connection: connection, kind: window as? any RelationalExplorerKindSupport, force: true) }
        }
        state.present(over: window?.window)
    }

    // MARK: Dependencies

    private func dependenciesSection(_ node: RelationalExplorerNode) -> some View {
        RelationalDetailsSection(title: "Dependencies") {
            if let dependencies = model.dependencies {
                dependencyList("Uses", dependencies.uses, empty: "Nothing the server knows of.")
                dependencyList("Used by", dependencies.usedBy, empty: "Nothing the server knows of.")
                if let note = dependencies.note {
                    Label(note, systemImage: "info.circle").font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Show All…") { window?.showDependencies(nil) }
                        .controlSize(.small)
                        .help("What it uses and what uses it, followed as far as they go")
                }
            } else if let error = model.dependenciesError {
                Text(error).font(.db(11)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Reading…").font(.db(11)).foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private func dependencyList(_ title: String, _ targets: [RelationalDefinitionTarget], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            if targets.isEmpty {
                Text(empty).font(.db(11.5)).foregroundStyle(Theme.textTertiary)
            }
            ForEach(Array(targets.prefix(30).enumerated()), id: \.offset) { _, target in
                Button {
                    Task { await window?.revealTarget(target, in: connection) }
                } label: {
                    Text(RelationalExplorerNames.describe(target))
                        .font(.db(12))
                        .foregroundStyle(Theme.accentText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("Reveal it in the sidebar")
                .accessibilityHint("Reveals it in the sidebar")
            }
            if targets.count > 30 {
                Text("And \(targets.count - 30) more: Show All… lists them.").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
    }
}

/// Several rows selected: how many, and which.
private struct RelationalDetailsSeveral: View {
    let selections: [RelationalTreeSelection]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(selections.count) Items Selected").font(.db(15, .semibold)).foregroundStyle(Theme.textPrimary)
            ForEach(Array(selections.prefix(14).enumerated()), id: \.offset) { _, selection in
                Label(selection.node?.title ?? "Connection", systemImage: selection.node?.symbol ?? "server.rack")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            if selections.count > 14 {
                Text("And \(selections.count - 14) more.").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
            Spacer()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A section of the Details pane: a small heading over its content. The kind's sections use it too.
struct RelationalDetailsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title.uppercased())
                .font(.db(10.5, .semibold))
                .foregroundStyle(Theme.textTertiary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }
}

/// Labels and values in two columns, the values selectable.
struct RelationalPropertyGrid: View {
    let rows: [(String, String)]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 5) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.0)
                        .font(.db(11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .gridColumnAlignment(.trailing)
                        .lineLimit(2)
                    Text(row.1)
                        .font(.db(12))
                        .foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                        .lineLimit(6)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
