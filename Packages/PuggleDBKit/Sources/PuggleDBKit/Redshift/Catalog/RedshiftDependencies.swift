import Foundation

extension RedshiftCatalogReader {
    /// What a target reads and what reads it:
    /// - a table: the tables its foreign keys point at; the views and materialized views that read it and the tables
    ///   whose foreign keys point at it;
    /// - a view or materialized view: what it reads, and what reads it.
    ///
    /// Views come from `pg_depend` and `pg_rewrite` in the object's database (dg/r_DROP_TABLE.html), materialized
    /// views over other materialized views from SVV_MV_DEPENDENCY. Late-binding views and the code of functions and
    /// procedures aren't followed: Redshift records nothing for them.
    public static func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        let note = "Late-binding views and the code of functions and procedures aren’t followed: Redshift records nothing for them."
        guard case .object(let ref, let kind) = target else { return RelationalDependencies(note: note) }
        let sql = RedshiftCatalogSQL(session: session)
        let graph = try await RedshiftDependencyGraph.read(in: ref.database, sql: sql, session: session)
        var uses = graph.read(by: ref).map { RelationalDefinitionTarget.object($0.ref, $0.kind.relationalKind) }
        var usedBy = graph.readers(of: ref).map { RelationalDefinitionTarget.object($0.ref, $0.kind.relationalKind) }
        if kind == .table {
            let keys = try await keyRows(of: ref, sql: sql, session: session)
            for key in RedshiftCatalogRows.foreignKeys(keys.foreign ?? [], sql: sql) {
                if let table = key.foreignKey?.table, !uses.contains(.object(table, .table)) { uses.append(.object(table, .table)) }
            }
            for reference in RedshiftCatalogRows.references(keys.exported ?? []) where !usedBy.contains(.object(reference.table, .table)) {
                usedBy.append(.object(reference.table, .table))
            }
        }
        return RelationalDependencies(uses: uses, usedBy: usedBy, note: note)
    }

    /// The views and materialized views that read an object, directly or through each other, in the order they can be
    /// made again (each after everything it reads), with their owners and the statements that make them: what a
    /// rebuild of the object drops (in reverse) and makes again. Late-binding views aren't among them; they keep
    /// working when what they read is made again under the same name.
    public static func dependentViews(of ref: RelationalObjectRef, session: any RelationalSession) async throws -> [RedshiftDependentObject] {
        let sql = RedshiftCatalogSQL(session: session)
        let graph = try await RedshiftDependencyGraph.read(in: ref.database, sql: sql, session: session)
        let dependents = graph.dependents(of: ref)
        guard !dependents.isEmpty else { return [] }
        let definitions = try await session.withConnection(to: ref.database) { connection in
            try await RedshiftDependencyGraph.definitions(of: dependents.map(\.ref), sql: sql, on: connection)
        }
        return dependents.map { dependent in
            var object = dependent
            if let text = definitions[RelationalObjectRef(database: ref.database, schema: dependent.ref.schema, name: dependent.ref.name)] {
                object.definition = RedshiftDefinitions.viewStatement(text, ref: dependent.ref, kind: dependent.kind, sql: sql)
            }
            return object
        }
    }
}

/// Which views read which objects in one database, as `pg_depend` and SVV_MV_DEPENDENCY record it.
///
/// A materialized view keeps its rows in a table of its own (`mv_tbl__name__0`); a view that reads that table is the
/// materialized view itself, so the table stands for it here.
struct RedshiftDependencyGraph: Sendable {
    /// One view that reads one object.
    struct Edge: Hashable, Sendable {
        var reader: RelationalObjectRef
        var readerOwner: String
        var object: RelationalObjectRef
    }

    var edges: [Edge]
    /// The views that are materialized views.
    var materialized: Set<RelationalObjectRef>

    /// Every view's reads in the database: `pg_depend` joined to `pg_rewrite` (leader node, catalog tables only), and
    /// SVV_MV_DEPENDENCY (a system view, read on its own), when Redshift answers it.
    static func read(in database: String, sql: RedshiftCatalogSQL, session: any RelationalSession) async throws -> RedshiftDependencyGraph {
        let views = "SELECT DISTINCT dn.nspname AS schema_name, dc.relname AS name, du.usename AS owner, sn.nspname AS ref_schema, sc.relname AS ref_name"
            + " FROM pg_depend d JOIN pg_rewrite r ON r.oid = d.objid JOIN pg_class dc ON dc.oid = r.ev_class"
            + " JOIN pg_namespace dn ON dn.oid = dc.relnamespace JOIN pg_class sc ON sc.oid = d.refobjid"
            + " JOIN pg_namespace sn ON sn.oid = sc.relnamespace LEFT JOIN pg_user du ON du.usesysid = dc.relowner WHERE dc.oid <> sc.oid"
        let materializedViews = "SELECT * FROM svv_mv_dependency WHERE database_name = " + sql.literal(database)
        let (viewRows, mvRows) = try await session.withConnection(to: database) { connection in
            (try await RedshiftCatalogQueries.rows(views, on: connection), try await RedshiftCatalogQueries.optionalRows(materializedViews, on: connection))
        }
        func ref(_ schema: String, _ name: String) -> RelationalObjectRef {
            RelationalObjectRef(database: database, schema: schema, name: name)
        }
        var edges: [Edge] = []
        var materialized: Set<RelationalObjectRef> = []
        for row in viewRows {
            let reader = ref(row.name("schema_name"), row.name("name"))
            let object = ref(row.name("ref_schema"), row.name("ref_name"))
            if let owner = storageOwner(object.name), ScalarName.same(owner, reader.name), ScalarName.same(object.schema, reader.schema) {
                materialized.insert(reader)
                continue
            }
            edges.append(Edge(reader: reader, readerOwner: row.name("owner"), object: object))
        }
        for row in mvRows ?? [] {
            let reader = ref(row.name("schema_name"), row.name("name"))
            materialized.insert(reader)
            let object = ref(row.name("dependent_schema_name"), row.name("dependent_name"))
            materialized.insert(object)
            if !edges.contains(where: { $0.reader == reader && $0.object == object }) {
                edges.append(Edge(reader: reader, readerOwner: "", object: object))
            }
        }
        // A view over a materialized view's rows reads the materialized view.
        edges = edges.map { edge in
            var edge = edge
            if let owner = storageOwner(edge.object.name) { edge.object = RelationalObjectRef(database: database, schema: edge.object.schema, name: owner) }
            return edge
        }
        return RedshiftDependencyGraph(edges: edges, materialized: materialized)
    }

    /// The materialized view a table keeps the rows of (`mv_tbl__sales_mv__0` is `sales_mv`'s); nil for any other name.
    static func storageOwner(_ name: String) -> String? {
        guard name.hasPrefix("mv_tbl__"), let end = name.range(of: "__", options: .backwards), end.lowerBound > name.index(name.startIndex, offsetBy: 8),
              name[end.upperBound...].allSatisfy(\.isNumber), !name[end.upperBound...].isEmpty else { return nil }
        return String(name[name.index(name.startIndex, offsetBy: 8)..<end.lowerBound])
    }

    private func kind(of ref: RelationalObjectRef) -> RedshiftObjectKind {
        materialized.contains(ref) ? .materializedView : .view
    }

    /// What a view reads directly: views and materialized views as such, anything else as a table.
    func read(by ref: RelationalObjectRef) -> [RedshiftDependentObject] {
        var seen: Set<RelationalObjectRef> = []
        let readers = Set(edges.map(\.reader))
        return edges.filter { $0.reader == ref && seen.insert($0.object).inserted }.map { edge in
            RedshiftDependentObject(ref: edge.object, kind: readers.contains(edge.object) || materialized.contains(edge.object) ? kind(of: edge.object) : .table)
        }
    }

    /// The views and materialized views that read an object directly.
    func readers(of ref: RelationalObjectRef) -> [RedshiftDependentObject] {
        var seen: Set<RelationalObjectRef> = []
        return edges.filter { $0.object == ref && seen.insert($0.reader).inserted }.map {
            RedshiftDependentObject(ref: $0.reader, kind: kind(of: $0.reader), owner: $0.readerOwner)
        }
    }

    /// Every view and materialized view that reads an object, directly or not, each with its depth: one more than the
    /// deepest of what it reads among them, so making them again in depth order makes each after what it reads.
    func dependents(of ref: RelationalObjectRef) -> [RedshiftDependentObject] {
        var found: [RelationalObjectRef: RedshiftDependentObject] = [:]
        var queue = [ref]
        while let next = queue.popLast() {
            for reader in readers(of: next) where reader.ref != ref && found[reader.ref] == nil {
                found[reader.ref] = reader
                queue.append(reader.ref)
            }
        }
        var depths: [RelationalObjectRef: Int] = [:]
        func depth(_ object: RelationalObjectRef, visiting: Set<RelationalObjectRef>) -> Int {
            if let known = depths[object] { return known }
            let reads = edges.filter { $0.reader == object }.map(\.object).filter { found[$0] != nil && !visiting.contains($0) }
            let value = 1 + (reads.map { depth($0, visiting: visiting.union([object])) }.max() ?? 0)
            depths[object] = value
            return value
        }
        return found.values.map { dependent in
            var dependent = dependent
            dependent.depth = depth(dependent.ref, visiting: [])
            return dependent
        }
        .sorted { $0.depth != $1.depth ? $0.depth < $1.depth : ScalarName.precedes($0.ref.displayName, $1.ref.displayName) }
    }

    /// Each view's text from `pg_get_viewdef` (a regular view's query, a materialized view's CREATE), in one read.
    static func definitions(of refs: [RelationalObjectRef], sql: RedshiftCatalogSQL,
                            on connection: any RelationalConnection) async throws -> [RelationalObjectRef: String] {
        guard let database = refs.first?.database else { return [:] }
        let conditions = refs.map { "(n.nspname = " + sql.literal($0.schema) + " AND c.relname = " + sql.literal($0.name) + ")" }
        let statement = "SELECT n.nspname AS schema_name, c.relname AS name, pg_get_viewdef(c.oid, true) AS definition FROM pg_class c"
            + " JOIN pg_namespace n ON n.oid = c.relnamespace WHERE " + conditions.joined(separator: " OR ")
        var definitions: [RelationalObjectRef: String] = [:]
        for row in try await RedshiftCatalogQueries.rows(statement, on: connection) {
            if let text = row.text("definition") {
                definitions[RelationalObjectRef(database: database, schema: row.name("schema_name"), name: row.name("name"))] = text
            }
        }
        return definitions
    }
}
