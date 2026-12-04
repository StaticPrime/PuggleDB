import AppKit
import Observation
import PuggleDBKit

/// A table's (or a view's) structure tab: its columns, constraints, indexes, triggers and the foreign keys pointing at
/// it, read from the catalog, and the changes that can be made to them (`PostgresStructureActions`), each reviewed as
/// SQL before it runs. After a change, the tab, the explorer and DDL tabs read the table again.
@Observable
final class PostgresStructureModel {
    enum Section: String, CaseIterable, Identifiable {
        case columns = "Columns"
        case constraints = "Constraints"
        case indexes = "Indexes"
        case triggers = "Triggers"
        case references = "Referenced By"
        case definition = "Definition"

        var id: Self { self }
    }

    let relation: PGRelationRef
    let connection: PostgresOpenConnection
    @ObservationIgnored weak var workspace: PostgresWorkspaceModel?
    private(set) var details: PGTableDetails?
    private(set) var isLoading = false
    /// Why the structure couldn't be read.
    private(set) var loadError: String?
    var notice: (text: String, isError: Bool)?
    var section: Section = .columns
    /// The rows selected, by their names' scalars (the tables' IDs): of two whose names differ only in how an accent is
    /// written, each is selected on its own.
    var selectedColumn: ScalarName?
    var selectedConstraint: ScalarName?
    var selectedIndex: ScalarName?
    var selectedTrigger: ScalarName?
    /// A foreign key pointing here, by its table and name ("public.order_items/order_items_order_id_fkey").
    var selectedReference: ScalarName?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(relation: PGRelationRef, connection: PostgresOpenConnection, workspace: PostgresWorkspaceModel?) {
        self.relation = relation
        self.connection = connection
        self.workspace = workspace
    }

    /// What it is: a table, a view…, as last read (or as the explorer listed it, until then).
    var kind: PGRelationKind? { details?.relation.kind ?? workspace?.relation(relation, in: connection.id)?.kind }

    /// Whether ALTER TABLE changes it: a table or a partitioned one.
    var isTable: Bool { kind == .table || kind == .partitionedTable }

    /// Whether changes can be made: connected, and not read-only.
    var canChange: Bool { connection.session != nil && !connection.isReadOnly }

    /// The sections its kind has.
    var sections: [Section] {
        switch kind {
        case .view: (details?.triggers.isEmpty ?? true) ? [.columns, .definition] : [.columns, .triggers, .definition]
        case .materializedView: [.columns, .indexes, .definition]
        case .foreignTable: [.columns, .constraints]
        default: [.columns, .constraints, .indexes, .triggers, .references]
        }
    }

    /// The constraints shown: NOT NULL ones (PostgreSQL 18 lists them) are in the columns' Not Null instead.
    var constraints: [PGConstraint] { details?.constraints.filter { $0.kind != .notNull } ?? [] }

    func count(_ section: Section) -> Int? {
        guard let details else { return nil }
        return switch section {
        case .columns: details.columns.count
        case .constraints: constraints.count
        case .indexes: details.indexes.count
        case .triggers: details.triggers.count
        case .references: details.referencedBy.count
        case .definition: nil
        }
    }

    var symbol: String { TreeCellView.symbol(kind ?? .table) }

    // MARK: Reading

    /// Reads the structure (again); the explorer shows what's read too.
    func load() {
        task?.cancel()
        guard let session = connection.session, let catalog = connection.catalog else {
            loadError = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        let relation = relation
        task = Task { [weak self] in
            do {
                let details = try await catalog.details(relation, session)
                guard let self, !Task.isCancelled else { return }
                self.details = details
                loadError = nil
                isLoading = false
                if !sections.contains(section) { section = .columns }
                workspace?.schemaNode(of: relation, in: connection.id)?.setDetails(details)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                loadError = OpenConnection.message(error)
                isLoading = false
            }
        }
    }

    /// Shows a section with one of its rows selected (the explorer's rows open it this way).
    func select(_ section: Section, _ name: String) {
        self.section = section
        let name = ScalarName(name)
        switch section {
        case .columns: selectedColumn = name
        case .constraints: selectedConstraint = name
        case .indexes: selectedIndex = name
        case .triggers: selectedTrigger = name
        case .references: selectedReference = name
        case .definition: break
        }
    }

    func close() {
        task?.cancel()
    }

    // MARK: Changes

    private var window: NSWindow? { workspace?.hostWindow }

    /// After a change: says what was done, and everything showing the table reads it again (this tab too).
    private func changed(_ message: String) {
        notice = (message, false)
        if let workspace {
            workspace.structureChanged(relation, in: connection)
        } else {
            load()
        }
    }

    func addColumn() {
        guard let details, canChange else { return }
        PostgresStructureActions.addColumn(to: details, connection: connection, over: window) { [weak self] in self?.changed($0) }
    }

    func editColumn(_ name: String) {
        guard let details, canChange, let column = details.columns.first(where: { ScalarName.same($0.name, name) }) else { return }
        PostgresStructureActions.editColumn(column, of: details, connection: connection, over: window) { [weak self] in self?.changed($0) }
    }

    func dropColumn(_ name: String) {
        guard let details, canChange, let column = details.columns.first(where: { ScalarName.same($0.name, name) }) else { return }
        PostgresStructureActions.dropColumn(column, of: details, connection: connection, over: window) { [weak self] in
            self?.selectedColumn = nil
            self?.changed($0)
        }
    }

    func addIndex(on column: String? = nil) {
        guard let details, canChange else { return }
        PostgresStructureActions.addIndex(to: details, connection: connection, over: window, startingWith: column) { [weak self] in self?.changed($0) }
    }

    func dropIndex(_ name: String) {
        guard let details, canChange, let index = details.indexes.first(where: { ScalarName.same($0.name, name) }) else { return }
        PostgresStructureActions.dropIndex(index, of: details, connection: connection, over: window) { [weak self] in
            self?.selectedIndex = nil
            self?.changed($0)
        }
    }

    func addForeignKey(on column: String? = nil) {
        guard let details, canChange else { return }
        PostgresStructureActions.addForeignKey(to: details, connection: connection, over: window, startingWith: column) { [weak self] in
            self?.changed($0)
        }
    }

    func addConstraint(_ kind: PostgresConstraintForm.Kind) {
        guard let details, canChange else { return }
        PostgresStructureActions.addConstraint(kind, to: details, connection: connection, over: window) { [weak self] in self?.changed($0) }
    }

    func dropConstraint(_ name: String) {
        guard let details, canChange, let constraint = details.constraints.first(where: { ScalarName.same($0.name, name) }) else { return }
        PostgresStructureActions.dropConstraint(constraint, of: details, connection: connection, over: window) { [weak self] in
            self?.selectedConstraint = nil
            self?.changed($0)
        }
    }

    func dropTrigger(_ name: String) {
        guard let details, canChange, let trigger = details.triggers.first(where: { ScalarName.same($0.name, name) }) else { return }
        PostgresStructureActions.dropTrigger(trigger, of: details, connection: connection, over: window) { [weak self] in
            self?.selectedTrigger = nil
            self?.changed($0)
        }
    }

    // MARK: Elsewhere

    func showDDL() {
        workspace?.openDDL(.relation(relation), named: relation.name, schema: relation.schema, in: connection)
    }

    func showDDL(_ object: PGObjectRef, named name: String) {
        workspace?.openDDL(object, named: name, schema: relation.schema, in: connection)
    }

    func openRows() {
        workspace?.openTable(relation, in: connection)
    }

    func openStructure(of table: PGRelationRef) {
        workspace?.openStructure(table, in: connection)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension PostgresStructureModel: Hashable {
    static func == (lhs: PostgresStructureModel, rhs: PostgresStructureModel) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

#if DEBUG
extension PostgresStructureModel {
    /// Shows `details` as if they were read, for the self-test's checks, which have no server to read them from.
    func show(_ details: PGTableDetails) {
        self.details = details
    }
}
#endif
