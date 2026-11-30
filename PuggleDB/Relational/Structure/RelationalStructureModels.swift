import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A table's or a view's structure: its columns, keys, indexes, constraints, triggers, storage and options, each
/// changed through a sheet that shows its SQL (Structure area). The window opens it
/// (`RelationalWorkspaceModel.openStructure`). Until the Structure area builds it, it shows which object it's for.
@Observable
final class RelationalStructureModel: RelationalDatabaseTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// The table or view.
    let object: RelationalObjectRef

    init(connection: RelationalOpenConnection, object: RelationalObjectRef) {
        self.connection = connection
        self.object = object
    }

    /// What a structure tab shows, so opening the same object's structure again brings it forward.
    static func identity(for object: RelationalObjectRef) -> String {
        "structure:\(object.database).\(object.schema).\(object.name)"
    }

    var database: String { object.database }

    var tabArea: RelationalTabArea { .structure }

    var tabTitle: String { object.name }

    var tabSymbol: String { "list.bullet.rectangle" }

    var tabIdentity: String? { Self.identity(for: object) }

    func close() {}

    func makeView(app: AppModel) -> AnyView {
        AnyView(EmptyStateView(symbol: "list.bullet.rectangle", title: object.displayName, message: "Structure, in \(object.database) on \(connection.name)"))
    }
}

/// An object's SQL, read-only, as Show DDL and Script As ▸ write it (`RelationalScriptKind`), with Open in Console, Copy
/// and Save As… (Structure area). The window opens it (`RelationalWorkspaceModel.openDDL`). Until the Structure area
/// builds it, it shows what it's for.
@Observable
final class RelationalDDLModel: RelationalTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// What the script is of.
    let target: RelationalDefinitionTarget
    /// The kind of script: CREATE for Show DDL.
    let kind: RelationalScriptKind

    init(connection: RelationalOpenConnection, target: RelationalDefinitionTarget, kind: RelationalScriptKind) {
        self.connection = connection
        self.target = target
        self.kind = kind
    }

    /// What a definition tab shows, so asking for the same script of the same object again brings it forward.
    static func identity(for target: RelationalDefinitionTarget, kind: RelationalScriptKind) -> String {
        "ddl:\(kind.rawValue):\(String(reflecting: target))"
    }

    var tabArea: RelationalTabArea { .structure }

    var tabTitle: String { target.name }

    var tabSymbol: String { "doc.plaintext" }

    var tabIdentity: String? { Self.identity(for: target, kind: kind) }

    func close() {}

    func makeView(app: AppModel) -> AnyView {
        AnyView(EmptyStateView(symbol: "doc.plaintext", title: target.name, message: "\(kind.displayName) script, on \(connection.name)"))
    }
}

/// A database's diagram (or one schema's): its tables and the foreign keys between them, generated from the catalog
/// (Structure area). The window opens it (`RelationalWorkspaceModel.openDiagram`). Until the Structure area builds it,
/// it shows what it's for.
@Observable
final class RelationalDiagramModel: RelationalDatabaseTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    let database: String
    /// The schema it shows; nil for every schema.
    let schema: String?

    init(connection: RelationalOpenConnection, database: String, schema: String?) {
        self.connection = connection
        self.database = database
        self.schema = schema
    }

    /// What a diagram tab shows, so asking for the same diagram again brings it forward.
    static func identity(database: String, schema: String?) -> String {
        "diagram:\(database).\(schema ?? "*")"
    }

    var tabArea: RelationalTabArea { .structure }

    var tabTitle: String { schema.map { "\($0) Diagram" } ?? "Diagram" }

    var tabSymbol: String { "point.3.connected.trianglepath.dotted" }

    var tabIdentity: String? { Self.identity(database: database, schema: schema) }

    func close() {}

    func makeView(app: AppModel) -> AnyView {
        AnyView(EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: tabTitle, message: "\(database) on \(connection.name)"))
    }
}
