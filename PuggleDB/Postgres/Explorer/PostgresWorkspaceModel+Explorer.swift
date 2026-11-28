import Foundation
import PuggleDBKit

/// What the explorer, the structure tabs and the DDL tabs ask of the window's workspace: where a relation is, and
/// keeping everything that shows an object up to date after it changes.
extension PostgresWorkspaceModel {
    /// The explorer's node for the schema a relation is in.
    func schemaNode(of relation: PGRelationRef, in id: ConnectionProfile.ID) -> PostgresSchemaNode? {
        connection(id)?.database(relation.database)?.schema(relation.schema)
    }

    /// A relation as its schema last listed it (its kind, its estimated rows…).
    func relation(_ ref: PGRelationRef, in id: ConnectionProfile.ID) -> PGRelation? {
        schemaNode(of: ref, in: id)?.relation(ref.name)
    }

    /// After a table's columns, keys, indexes or triggers changed: the explorer's rows under it read them again, and
    /// so do its structure tabs and the DDL tabs of it and what's in it.
    func structureChanged(_ ref: PGRelationRef, in connection: PostgresOpenConnection) {
        for tab in tabs where tab.connection.id == connection.id {
            if let structure = tab.structure, structure.relation == ref { structure.load() }
            if let ddl = tab.ddl, ddl.relation == ref { ddl.load() }
        }
        guard let schema = connection.database(ref.database)?.schema(ref.schema), schema.details[ref.name] != nil else { return }
        Task { await schema.loadDetails(of: ref.name) }
    }

    /// After something was made, renamed or dropped in a schema: it lists what's in it again.
    func schemaChanged(database: String, schema: String, in connection: PostgresOpenConnection) async {
        guard let database = connection.database(database) else { return }
        if database.schema(schema) == nil { await database.loadSchemas() }
        await database.schema(schema)?.loadObjects()
    }

    /// The tabs on a relation that's gone (renamed or dropped) close.
    func closeTabs(on ref: PGRelationRef, in connection: PostgresOpenConnection) {
        closeTabs { $0.connection.id == connection.id && $0.relation == ref }
    }

    /// The tabs in a schema that's gone close.
    func closeTabs(inSchema schema: String, database: String, in connection: PostgresOpenConnection) {
        closeTabs { tab in
            guard tab.connection.id == connection.id, tab.database == database else { return false }
            if let relation = tab.relation { return relation.schema == schema }
            return tab.ddl?.schema == schema
        }
    }

    /// The tabs on a database that's gone close.
    func closeTabs(inDatabase database: String, in connection: PostgresOpenConnection) {
        closeTabs { $0.connection.id == connection.id && ($0.database == database || $0.ddl?.object == .database(database)) }
    }
}

extension PostgresTab {
    /// The structure it shows, when it's a structure tab.
    var structure: PostgresStructureModel? {
        if case .structure(let model) = kind { model } else { nil }
    }

    /// The definition it shows, when it's a DDL tab.
    var ddl: PostgresDDLModel? {
        if case .ddl(let model) = kind { model } else { nil }
    }
}
