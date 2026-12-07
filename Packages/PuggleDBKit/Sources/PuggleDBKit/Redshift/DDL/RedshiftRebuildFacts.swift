import Foundation

/// What a rebuild keeps that a table's details don't say, read from the server before its plan is written
/// (`RedshiftTablePlanner.plan(_:for:dialect:session:)`): the table's layout, its grants, the views over it, who runs the
/// change, and where its identity columns' numbering has got to.
public struct RedshiftRebuildFacts: Hashable, Sendable {
    /// The table's distribution, sort key, encodings and BACKUP; nil when they couldn't be read.
    public var layout: RedshiftTableLayout?
    /// Whether the table's own facts said whether it's ENCODE AUTO, rather than SHOW TABLE alone (which never writes
    /// ENCODE AUTO).
    public var knowsEncodeAuto: Bool
    /// A temporary table, which lasts only as long as its session.
    public var isTemporary: Bool
    /// The user the change runs as: a table owned by someone else is given back to them.
    public var user: String
    /// Whether `user` is a superuser, who sees every grant SHOW GRANTS lists; nil when it couldn't be read.
    public var isSuperuser: Bool?
    /// The table's grants, as SHOW GRANTS lists them to `user`; nil when they couldn't be read.
    public var grants: [RedshiftGrant]?
    /// The views and materialized views over the table, in the order they're made again (each after what it uses); nil
    /// when they weren't read.
    public var dependents: [RedshiftDependentView]?
    /// The smallest and largest value of each identity column whose values the copy keeps, by the column's name in the
    /// table; a column without rows isn't listed.
    public var identityRanges: [String: RedshiftIdentityRange]
    /// What couldn't be read, each in a sentence, for the plan's notes.
    public var notes: [String]

    public init(layout: RedshiftTableLayout? = nil, knowsEncodeAuto: Bool = false, isTemporary: Bool = false, user: String = "",
                isSuperuser: Bool? = nil, grants: [RedshiftGrant]? = nil, dependents: [RedshiftDependentView]? = nil,
                identityRanges: [String: RedshiftIdentityRange] = [:], notes: [String] = []) {
        self.layout = layout
        self.knowsEncodeAuto = knowsEncodeAuto
        self.isTemporary = isTemporary
        self.user = user
        self.isSuperuser = isSuperuser
        self.grants = grants
        self.dependents = dependents
        self.identityRanges = identityRanges
        self.notes = notes
    }
}

/// The smallest and largest values an identity column holds.
public struct RedshiftIdentityRange: Hashable, Sendable {
    public var lowest: Int64
    public var highest: Int64

    public init(lowest: Int64, highest: Int64) {
        self.lowest = lowest
        self.highest = highest
    }
}

/// A view or materialized view over a table a rebuild drops: what it takes to make it again as it was.
public struct RedshiftDependentView: Hashable, Sendable {
    public var ref: RelationalObjectRef
    /// `.view` or `.materializedView`.
    public var kind: RelationalObjectKind
    /// The statement that makes it: CREATE VIEW or CREATE MATERIALIZED VIEW, without a closing semicolon.
    public var definition: String
    public var owner: String
    public var comment: String?
    /// Its columns' comments, by column name.
    public var columnComments: [String: String]
    public var grants: [RedshiftGrant]

    public init(ref: RelationalObjectRef, kind: RelationalObjectKind = .view, definition: String, owner: String = "", comment: String? = nil,
                columnComments: [String: String] = [:], grants: [RedshiftGrant] = []) {
        self.ref = ref
        self.kind = kind
        self.definition = definition
        self.owner = owner
        self.comment = comment
        self.columnComments = columnComments
        self.grants = grants
    }
}

/// Where the DDL area reads what it needs of the catalog: an object's CREATE statement and details (the catalog
/// reader's SHOW TABLE and SHOW VIEW), and its grants (the access area's SHOW GRANTS). The dialect's own by default;
/// tests give their own.
struct RedshiftDDLSources: Sendable {
    var definition: @Sendable (RelationalDefinitionTarget, any RelationalSession) async throws -> String
    var details: @Sendable (RelationalObjectRef, any RelationalSession) async throws -> RelationalTableDetails
    var grants: @Sendable (RedshiftGrantObject, any RelationalSession) async throws -> [RedshiftGrant]
    /// A database's schemas, with their owners and comments.
    var schemas: @Sendable (String, any RelationalSession) async throws -> [RelationalSchema] = { _, _ in [] }

    /// The dialect's catalog reader and the access area's grant reader.
    static func standard(_ dialect: RedshiftDialect) -> Self {
        let catalog = dialect.catalog
        return Self(definition: { target, session in try await catalog.definition(of: target, session: session) },
                    details: { ref, session in try await catalog.details(of: ref, session: session) },
                    grants: { object, session in try await RedshiftGrantCatalog.grants(on: object, session: session) },
                    schemas: { database, session in try await catalog.schemas(in: database, session: session) })
    }
}

/// What depends on what among a database's tables and views, from the catalog's dependency records
/// (`pg_depend`): a view, or a materialized view, depends on the tables and views its query reads. Late-binding views
/// (WITH NO SCHEMA BINDING) record none: they find what they read when they're queried.
enum RedshiftDDLDependencies {
    /// A relation that uses another, by schema and name.
    struct Link: Hashable, Sendable {
        var schema: String
        var name: String
        var owner: String
    }

    /// The views over any of `relations`, and the relation each reads: a rewrite rule that belongs to a view
    /// (an internal dependency) and reads a relation (a normal one).
    static func viewsQuery(over relations: [(schema: String, name: String)]) -> String {
        let conditions = relations.map { relation in
            "(used_ns.nspname = " + RedshiftLiterals.string(relation.schema) + " AND used.relname = " + RedshiftLiterals.string(relation.name) + ")"
        }
        return """
            SELECT DISTINCT view_ns.nspname AS view_schema, view.relname AS view_name, pg_catalog.pg_get_userbyid(view.relowner) AS view_owner,
                   used_ns.nspname AS used_schema, used.relname AS used_name
            FROM pg_catalog.pg_class AS used
            JOIN pg_catalog.pg_depend AS reads ON reads.refobjid = used.oid
            JOIN pg_catalog.pg_depend AS belongs ON belongs.objid = reads.objid AND belongs.deptype = 'i'
            JOIN pg_catalog.pg_class AS view ON view.oid = belongs.refobjid AND view.oid <> used.oid AND view.relkind = 'v'
            JOIN pg_catalog.pg_namespace AS used_ns ON used_ns.oid = used.relnamespace
            JOIN pg_catalog.pg_namespace AS view_ns ON view_ns.oid = view.relnamespace
            WHERE \(conditions.joined(separator: " OR "))
            ORDER BY 1, 2
            """
    }

    /// The relations a view reads: the same records, from the view's side.
    static func usedQuery(by view: RelationalObjectRef) -> String {
        """
        SELECT DISTINCT used_ns.nspname AS used_schema, used.relname AS used_name, used.relkind AS used_kind
        FROM pg_catalog.pg_class AS view
        JOIN pg_catalog.pg_namespace AS view_ns ON view_ns.oid = view.relnamespace
        JOIN pg_catalog.pg_depend AS belongs ON belongs.refobjid = view.oid AND belongs.deptype = 'i'
        JOIN pg_catalog.pg_depend AS reads ON reads.objid = belongs.objid AND reads.refobjid <> view.oid
        JOIN pg_catalog.pg_class AS used ON used.oid = reads.refobjid
        JOIN pg_catalog.pg_namespace AS used_ns ON used_ns.oid = used.relnamespace
        WHERE view_ns.nspname = \(RedshiftLiterals.string(view.schema)) AND view.relname = \(RedshiftLiterals.string(view.name)) AND view.relkind IN ('r', 'v')
        ORDER BY 1, 2
        """
    }

    /// Every view over `table`, those over its views included, each after the ones it reads: the order they're made in.
    /// At most `limit` of them, so a tangle can't keep it reading.
    static func views(over table: RelationalObjectRef, session: any RelationalSession, limit: Int = 500) async throws -> [Link] {
        let database = table.database.isEmpty ? session.defaultDatabase : table.database
        var found: [Link] = []
        var reads: [Link: Set<Link>] = [:]
        var frontier = [(schema: table.schema, name: table.name)]
        var seen: Set<String> = [table.schema + "\u{0}" + table.name]
        while !frontier.isEmpty, found.count < limit {
            try Task.checkCancellation()
            let result = try await session.query(viewsQuery(over: frontier), in: database)
            var next: [(schema: String, name: String)] = []
            for row in result.rows {
                guard let schema = result.value("view_schema", in: row), let name = result.value("view_name", in: row) else { continue }
                let link = Link(schema: schema, name: name, owner: result.value("view_owner", in: row) ?? "")
                if let usedSchema = result.value("used_schema", in: row), let usedName = result.value("used_name", in: row),
                   usedSchema != table.schema || usedName != table.name {
                    reads[link, default: []].insert(Link(schema: usedSchema, name: usedName, owner: ""))
                }
                if seen.insert(schema + "\u{0}" + name).inserted {
                    found.append(link)
                    next.append((schema, name))
                }
            }
            frontier = next
        }
        return ordered(Array(found.prefix(limit)), reads: reads)
    }

    /// The views each after the views it reads; a cycle keeps the order they were found in.
    static func ordered(_ views: [Link], reads: [Link: Set<Link>]) -> [Link] {
        func key(_ link: Link) -> String { link.schema + "\u{0}" + link.name }
        let keys = Set(views.map(key))
        var placed: [Link] = []
        var isPlaced: Set<String> = []
        while placed.count < views.count {
            let ready = views.first { view in
                !isPlaced.contains(key(view)) && (reads[view] ?? []).allSatisfy { !keys.contains(key($0)) || isPlaced.contains(key($0)) }
            } ?? views.first { !isPlaced.contains(key($0)) }
            guard let ready else { break }
            isPlaced.insert(key(ready))
            placed.append(ready)
        }
        return placed
    }
}

extension RedshiftRebuildFacts {
    /// Reads what a plan for `edits` needs: the layout always (for what can change in place), the rest only when the
    /// edits rebuild the table. On Serverless each read is a billed query.
    static func read(for edits: [RelationalTableEdit], details: RelationalTableDetails, dialect: RedshiftDialect, session: any RelationalSession,
                     sources: RedshiftDDLSources) async throws -> RedshiftRebuildFacts {
        let ref = details.object.ref
        var facts = RedshiftRebuildFacts(user: session.user)
        facts.isTemporary = ref.schema.lowercased().hasPrefix("pg_temp")
        let fromDetails = RedshiftTablePlanner.layout(of: details)
        facts.knowsEncodeAuto = RedshiftTablePlanner.knowsEncodeAuto(details)
        if details.definition.flatMap(RedshiftTableDefinition.init) != nil {
            facts.layout = fromDetails
            facts.isTemporary = facts.isTemporary || details.definition.flatMap(RedshiftTableDefinition.init)?.isTemporary == true
        } else {
            do {
                let shown = try await sources.definition(.object(ref, .table), session)
                if let definition = RedshiftTableDefinition(shown) {
                    var withDefinition = details
                    withDefinition.definition = shown
                    facts.layout = RedshiftTablePlanner.layout(of: withDefinition) ?? definition.layout
                    facts.isTemporary = facts.isTemporary || definition.isTemporary
                } else {
                    facts.layout = fromDetails
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                facts.layout = fromDetails
                if fromDetails == nil {
                    facts.notes.append("The table’s distribution, sort key and encodings couldn’t be read (\(Self.message(error))), so a copy gets Redshift’s AUTO ones.")
                }
            }
        }
        let first = RedshiftTablePlanner(details: details, names: RedshiftDDLNames(dialect), facts: facts).plan(edits)
        guard first.requiresRebuild else { return facts }

        // SHOW GRANTS lists every grant only to a superuser (dg/r_SHOW_GRANTS.html, "Required permissions").
        facts.isSuperuser = try? await RedshiftHealthAccess.read(in: ref.database, on: session)?.isSuperuser
        do {
            facts.grants = try await sources.grants(.table(ref), session)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            facts.notes.append("The table’s grants couldn’t be read (\(Self.message(error))), so they aren’t given back: grant them again afterwards.")
        }

        var dependents: [RedshiftDependentView] = []
        for link in try await RedshiftDDLDependencies.views(over: ref, session: session) {
            try Task.checkCancellation()
            let viewRef = RelationalObjectRef(database: ref.database, schema: link.schema, name: link.name)
            do {
                let viewDetails = try await sources.details(viewRef, session)
                let kind: RelationalObjectKind = viewDetails.object.kind == .materializedView ? .materializedView : .view
                let shown = try await sources.definition(.object(viewRef, kind), session)
                var view = RedshiftDependentView(ref: viewRef, kind: kind, definition: RedshiftViewText.creating(shown, view: viewRef, kind: kind,
                                                                                                             names: RedshiftDDLNames(dialect)),
                                                 owner: viewDetails.object.owner.isEmpty ? link.owner : viewDetails.object.owner,
                                                 comment: RedshiftDDLText.nonEmpty(viewDetails.object.comment))
                if RedshiftViewText.isMaterialized(view.definition) { view.kind = .materializedView }
                for column in viewDetails.columns {
                    if let comment = RedshiftDDLText.nonEmpty(column.comment) { view.columnComments[column.name] = comment }
                }
                let grantType: RedshiftGrantObjectType = view.kind == .materializedView ? .materializedView : .view
                view.grants = (try? await sources.grants(.relation(grantType, viewRef), session)) ?? []
                dependents.append(view)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DatabaseError.configuration(message: "“\(ref.name)” can’t be rebuilt safely: the view “\(link.name)” over it couldn’t be read (\(Self.message(error))).")
            }
        }
        facts.dependents = dependents

        let planner = RedshiftTablePlanner(details: details, names: RedshiftDDLNames(dialect), facts: facts)
        let carried = planner.carriedIdentityColumns(edits)
        if !carried.isEmpty {
            let names = RedshiftDDLNames(dialect)
            let select = "SELECT " + carried.map { "MIN(" + names.quoted($0) + "), MAX(" + names.quoted($0) + ")" }.joined(separator: ", ")
                + " FROM " + names.qualified(ref)
            do {
                let result = try await session.query(select, in: ref.database.isEmpty ? session.defaultDatabase : ref.database)
                if let row = result.rows.first {
                    for (index, column) in carried.enumerated() {
                        guard row.indices.contains(index * 2 + 1), let low = row[index * 2].flatMap({ Int64($0) }),
                              let high = row[index * 2 + 1].flatMap({ Int64($0) }) else { continue }
                        facts.identityRanges[column] = RedshiftIdentityRange(lowest: low, highest: high)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                facts.notes.append("The identity columns’ values couldn’t be read (\(Self.message(error))), so new rows are numbered from their seeds again.")
            }
        }
        return facts
    }

    /// An error's message as the server gave it, without a closing period.
    static func message(_ error: any Error) -> String {
        var text = (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
        while text.hasSuffix(".") { text.removeLast() }
        return text
    }
}

/// A view's statement as a rebuild runs it: SHOW VIEW gives a view's query alone (dg/r_SHOW_VIEW.html), which becomes
/// a CREATE VIEW; a whole CREATE statement is kept as it is.
enum RedshiftViewText {
    /// The statement that makes the view, without a closing semicolon.
    static func creating(_ shown: String, view: RelationalObjectRef, kind: RelationalObjectKind, names: RedshiftDDLNames) -> String {
        let text = RedshiftDDLText.withoutClosingSemicolons(shown)
        let words = RedshiftDDLScanner.tokens(text).prefix(4).map(\.keyword)
        if words.first == "CREATE" { return text }
        let create = kind == .materializedView ? "CREATE MATERIALIZED VIEW " : "CREATE VIEW "
        return create + names.qualified(view) + " AS\n" + text
    }

    /// Whether the statement makes a materialized view.
    static func isMaterialized(_ statement: String) -> Bool {
        let words = RedshiftDDLScanner.tokens(statement).prefix(3).map(\.keyword)
        return words.count >= 3 && words[0] == "CREATE" && words[1] == "MATERIALIZED" && words[2] == "VIEW"
    }
}
