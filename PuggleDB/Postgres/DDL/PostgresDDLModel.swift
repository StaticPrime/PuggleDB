import AppKit
import Observation
import PuggleDBKit

/// A DDL tab: the SQL that creates an object as it is now (`PostgresDDL.definition`), to read, copy or open in a
/// console.
@Observable
final class PostgresDDLModel {
    let object: PGObjectRef
    /// What the tab is called: the object's name.
    let name: String
    /// The schema it's in, when it's in one.
    let schema: String?
    let connection: PostgresOpenConnection
    @ObservationIgnored weak var workspace: PostgresWorkspaceModel?
    private(set) var text: String?
    private(set) var error: String?
    private(set) var isLoading = false
    @ObservationIgnored private var task: Task<Void, Never>?

    init(object: PGObjectRef, name: String, schema: String?, connection: PostgresOpenConnection, workspace: PostgresWorkspaceModel?) {
        self.object = object
        self.name = name
        self.schema = schema
        self.connection = connection
        self.workspace = workspace
    }

    /// The database it's in (a database's own DDL is read in the connection's).
    var database: String {
        switch object {
        case .database(let name): name
        case .schema(let database, _), .function(let database, _), .type(let database, _), .extensionNamed(let database, _): database
        case .relation(let relation), .index(let relation, _), .trigger(let relation, _), .constraint(let relation, _): relation.database
        case .role: connection.profile.initialDatabase
        }
    }

    /// The table it's on or is, if any.
    var relation: PGRelationRef? {
        switch object {
        case .relation(let relation), .index(let relation, _), .trigger(let relation, _), .constraint(let relation, _): relation
        default: nil
        }
    }

    /// What kind of object, for the header: "Table", "Function", "Index".
    var kindName: String {
        switch object {
        case .database: "Database"
        case .schema: "Schema"
        case .relation(let relation): workspace?.relation(relation, in: connection.id)?.kind.displayName ?? "Table"
        case .function: "Function"
        case .type: "Type"
        case .index: "Index"
        case .trigger: "Trigger"
        case .constraint: "Constraint"
        case .role: "Role"
        case .extensionNamed: "Extension"
        }
    }

    var symbol: String {
        switch object {
        case .database: "cylinder"
        case .schema: "square.3.layers.3d"
        case .relation(let relation): TreeCellView.symbol(workspace?.relation(relation, in: connection.id)?.kind ?? .table)
        case .function: "function"
        case .type: "t.square"
        case .index: "list.number"
        case .trigger: "bolt"
        case .constraint: "checkmark.shield"
        case .role: "person"
        case .extensionNamed: "puzzlepiece.extension"
        }
    }

    /// The name as the header shows it: qualified with its schema.
    var displayName: String {
        switch object {
        case .relation(let relation): relation.qualifiedName
        case .database, .role: name
        default: schema.map { PostgresSQL.quoteIdentifier($0) + "." + name } ?? name
        }
    }

    var lineCount: Int { text.map { $0.reduce(into: 0) { count, character in if character == "\n" { count += 1 } } } ?? 0 }

    /// Reads the definition (again).
    func load() {
        task?.cancel()
        guard let session = connection.session, let catalog = connection.catalog else {
            error = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        let object = object
        task = Task { [weak self] in
            do {
                let text = try await catalog.definition(object, session)
                guard let self, !Task.isCancelled else { return }
                self.text = text
                error = nil
                isLoading = false
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.error = OpenConnection.message(error)
                isLoading = false
            }
        }
    }

    func copy() {
        guard let text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Opens the SQL in a new console, to change and run: in the object's database, or for a database's own DDL,
    /// in the connection's (CREATE DATABASE can't run inside the database it makes).
    func openInConsole() {
        guard let text, let workspace else { return }
        let database: String = if case .database = object { connection.profile.initialDatabase } else { self.database }
        workspace.openConsole(in: connection, database: database, script: text)
    }

    func close() {
        task?.cancel()
    }
}

extension PostgresDDLModel: Hashable {
    static func == (lhs: PostgresDDLModel, rhs: PostgresDDLModel) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}
