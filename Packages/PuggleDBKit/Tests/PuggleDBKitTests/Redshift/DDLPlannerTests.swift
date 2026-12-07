import Foundation
import Testing
@testable import PuggleDBKit

/// Amazon Redshift's structure changes: made in place where Redshift can, one change to each ALTER TABLE, else a
/// rebuild in one transaction that keeps the rows, the layout, the keys, the owner, the comments, the grants and what
/// depends on the table; and the deep copy an import's widening runs inside its own transaction.
@Suite("Redshift DDL planner")
struct RedshiftDDLPlannerTests {
    let orders = RelationalObjectRef(database: "dev", schema: "sales", name: "orders")

    /// SHOW TABLE's CREATE TABLE for `sales.orders`: an identity, a distribution key, a compound sort key and encodings.
    static let shown = """
        CREATE TABLE sales.orders (
            id bigint NOT NULL identity(1, 1) ENCODE az64,
            customer_id integer ENCODE az64 distkey,
            region character varying(20) ENCODE lzo,
            placed timestamp without time zone ENCODE raw,
            PRIMARY KEY (id)
        )
        DISTSTYLE KEY
        SORTKEY ( placed );
        """

    /// `sales.orders` as the catalog gives it, owned by ann, with comments on the table and a column.
    func details(definition: String? = Self.shown, referencedBy: [RelationalConstraintReference] = []) -> RelationalTableDetails {
        RelationalTableDetails(object: RelationalObject(ref: orders, kind: .table, owner: "ann", comment: "Every order"), columns: [
            RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "bigint", category: .integer), isNullable: false,
                                 identity: .always, identitySeed: "1", identityIncrement: "1"),
            RelationalColumnInfo(name: "customer_id", position: 2, type: RelationalColumnType(name: "integer", category: .integer)),
            RelationalColumnInfo(name: "region", position: 3, type: RelationalColumnType(name: "character varying(20)", category: .text),
                                 comment: "Where it ships"),
            RelationalColumnInfo(name: "placed", position: 4, type: RelationalColumnType(name: "timestamp without time zone", category: .timestamp)),
        ], constraints: [RelationalConstraint(name: "orders_pkey", kind: .primaryKey, columns: ["id"])], referencedBy: referencedBy,
           definition: definition)
    }

    func planner(_ facts: RedshiftRebuildFacts? = nil, details: RelationalTableDetails? = nil) -> RedshiftTablePlanner {
        RedshiftTablePlanner(details: details ?? self.details(), dialect: RedshiftDialect(), facts: facts)
    }

    @Test("Changes Redshift makes in place are an ALTER TABLE each, in one transaction")
    func inPlace() {
        let plan = planner().plan([
            .addColumn(RelationalColumnDraft(name: "Note", type: "varchar(100)", comment: "Free text")),
            .renameColumn(name: "region", to: "Ship_Region"),
            .setComment(column: nil, text: "Orders, one row each"),
            .addConstraint(RelationalConstraintDraft(name: "orders_customer_fkey", kind: .foreignKey, columns: ["customer_id"],
                                                     foreignKey: RelationalForeignKeyTarget(table: RelationalObjectRef(database: "dev", schema: "sales", name: "customers"),
                                                                                            columns: ["id"]))),
        ])
        #expect(plan.statements == [
            "ALTER TABLE sales.orders ADD COLUMN note varchar(100)",
            "COMMENT ON COLUMN sales.orders.note IS 'Free text'",
            "ALTER TABLE sales.orders RENAME COLUMN region TO ship_region",
            "COMMENT ON TABLE sales.orders IS 'Orders, one row each'",
            "ALTER TABLE sales.orders ADD CONSTRAINT orders_customer_fkey FOREIGN KEY (customer_id) REFERENCES sales.customers (id)",
        ])
        #expect(!plan.requiresRebuild && plan.runsInTransaction && plan.notes.isEmpty)

        let dropped = planner().plan([.dropColumn(name: "region"), .dropConstraint(name: "orders_pkey")])
        #expect(dropped.statements == ["ALTER TABLE sales.orders DROP COLUMN region", "ALTER TABLE sales.orders DROP CONSTRAINT orders_pkey"])
        #expect(dropped.runsInTransaction && !dropped.requiresRebuild)
        #expect(planner().plan([]).statements.isEmpty)
    }

    @Test("A VARCHAR made longer runs outside a transaction, one statement at a time, and only where Redshift widens it in place")
    func widening() {
        let widened = planner().plan([.alterColumn(name: "region", draft: RelationalColumnDraft(name: "region", type: "varchar(40)", comment: "Where it ships"))])
        #expect(widened.statements == ["ALTER TABLE sales.orders ALTER COLUMN region TYPE varchar(40)"])
        #expect(!widened.runsInTransaction && !widened.requiresRebuild && widened.notes.isEmpty)

        let withComment = planner().plan([
            .alterColumn(name: "region", draft: RelationalColumnDraft(name: "region", type: "varchar(40)", comment: "Where it goes")),
        ])
        #expect(withComment.statements == [
            "ALTER TABLE sales.orders ALTER COLUMN region TYPE varchar(40)",
            "COMMENT ON COLUMN sales.orders.region IS 'Where it goes'",
        ])
        #expect(!withComment.runsInTransaction)
        #expect(withComment.notes == [
            "Redshift makes a VARCHAR longer only outside a transaction, so each statement runs on its own: if one fails, the ones before it stay done.",
        ])

        // Shorter, another type, or a column in a key: a rebuild, in one transaction.
        for draft in [RelationalColumnDraft(name: "region", type: "varchar(10)", comment: "Where it ships"),
                      RelationalColumnDraft(name: "region", type: "char(20)", comment: "Where it ships")] {
            let plan = planner().plan([.alterColumn(name: "region", draft: draft)])
            #expect(plan.requiresRebuild && plan.runsInTransaction, "\(draft.type)")
        }
        let sortKey = planner().plan([.alterColumn(name: "placed", draft: RelationalColumnDraft(name: "placed", type: "timestamptz"))])
        #expect(sortKey.requiresRebuild)
        let encoded = RedshiftTablePlanner(details: details(definition: Self.shown.replacingOccurrences(of: "ENCODE lzo", with: "ENCODE bytedict")),
                                           dialect: RedshiftDialect())
        #expect(encoded.plan([.alterColumn(name: "region", draft: RelationalColumnDraft(name: "region", type: "varchar(40)", comment: "Where it ships"))])
            .requiresRebuild)

        // Redshift doesn't widen a column with a default, or one in a primary, unique or foreign key, another table's too.
        let longer = RelationalColumnDraft(name: "region", type: "varchar(40)", comment: "Where it ships")
        var withDefault = details()
        withDefault.columns[2].defaultExpression = "'north'::character varying"
        var defaulted = longer
        defaulted.defaultExpression = "'north'::character varying"
        #expect(planner(details: withDefault).plan([.alterColumn(name: "region", draft: defaulted)]).requiresRebuild)
        var unique = details()
        unique.constraints.append(RelationalConstraint(name: "orders_region_key", kind: .unique, columns: ["region"]))
        #expect(planner(details: unique).plan([.alterColumn(name: "region", draft: longer)]).requiresRebuild)
        let pointedAt = details(referencedBy: [RelationalConstraintReference(table: RelationalObjectRef(database: "dev", schema: "sales", name: "zones"),
                                                                             constraint: "zones_region_fkey", columns: ["region"], referencedColumns: ["region"])])
        #expect(planner(details: pointedAt).plan([.alterColumn(name: "region", draft: longer)]).requiresRebuild)
        let addedKey = planner().plan([.addConstraint(RelationalConstraintDraft(name: "orders_region_key", kind: .unique, columns: ["region"])),
                                       .alterColumn(name: "region", draft: longer)])
        #expect(addedKey.requiresRebuild)
    }

    @Test("A rebuild keeps the rows, layout, keys, owner, comments and grants, in one transaction, and never empties a table with TRUNCATE")
    func rebuild() throws {
        let layout = try #require(RedshiftTableLayout(details: details()))
        let facts = RedshiftRebuildFacts(layout: layout, knowsEncodeAuto: true, user: "admin", grants: [
            RedshiftGrant(privilege: "SELECT", object: .table(orders), grantee: .user("bob")),
            RedshiftGrant(privilege: "UPDATE", object: .table(orders), column: "customer_id", grantee: .role("clerks")),
            RedshiftGrant(privilege: "SELECT", object: .table(orders), grantee: .user("ann")),
        ], dependents: [], identityRanges: ["id": RedshiftIdentityRange(lowest: 1, highest: 500)])
        let plan = planner(facts).plan([
            .alterColumn(name: "customer_id", draft: RelationalColumnDraft(name: "client_id", type: "bigint")),
        ])
        #expect(plan.statements == [
            """
            CREATE TABLE sales.puggledb_rebuild_orders (
              id bigint GENERATED BY DEFAULT AS IDENTITY(501, 1) ENCODE AZ64 NOT NULL,
              client_id bigint ENCODE AZ64,
              region character varying(20) ENCODE LZO,
              placed timestamp without time zone ENCODE RAW
            )
            DISTSTYLE KEY DISTKEY (client_id)
            COMPOUND SORTKEY (placed)
            """,
            "INSERT INTO sales.puggledb_rebuild_orders (id, client_id, region, placed)\nSELECT id, CAST(customer_id AS bigint), region, placed\nFROM sales.orders",
            "DROP TABLE sales.orders",
            "ALTER TABLE sales.puggledb_rebuild_orders RENAME TO orders",
            "ALTER TABLE sales.orders ADD CONSTRAINT orders_pkey PRIMARY KEY (id)",
            "ALTER TABLE sales.orders OWNER TO ann",
            "COMMENT ON TABLE sales.orders IS 'Every order'",
            "COMMENT ON COLUMN sales.orders.region IS 'Where it ships'",
            "GRANT SELECT ON TABLE sales.orders TO bob",
            "GRANT UPDATE (client_id) ON TABLE sales.orders TO ROLE clerks",
        ])
        #expect(plan.requiresRebuild && plan.runsInTransaction)
        #expect(!RedshiftDDLTransactions.mustRunOneAtATime(plan.statements))
        #expect(!plan.statements.contains { $0.uppercased().hasPrefix("TRUNCATE") || $0.uppercased().contains("CASCADE") })
        #expect(plan.notes.contains("New rows in “id” are numbered from 501 on, after the values it has."))
        #expect(plan.notes.contains { $0.hasPrefix("“id” keeps its values, so the copy makes it GENERATED BY DEFAULT AS IDENTITY") })
        #expect(plan.notes.contains("The table keeps its distribution, sort key, encodings and BACKUP setting."))

        // Run by the table's owner: no OWNER TO.
        var ownFacts = facts
        ownFacts.user = "ann"
        #expect(!planner(ownFacts).plan([.moveColumn(name: "placed", to: 0)]).statements.contains { $0.contains("OWNER TO") })
        let moved = planner(ownFacts).plan([.moveColumn(name: "placed", to: 0)])
        #expect(moved.statements.first?.contains("(\n  placed timestamp without time zone ENCODE RAW,\n  id bigint") == true)
    }

    @Test("A rebuild sets the views over the table and other tables' foreign keys aside, and makes them again as they were")
    func rebuildDependents() throws {
        let lines = RelationalObjectRef(database: "dev", schema: "sales", name: "lines")
        let recent = RelationalObjectRef(database: "dev", schema: "sales", name: "recent")
        let byRegion = RelationalObjectRef(database: "dev", schema: "sales", name: "by_region")
        let facts = RedshiftRebuildFacts(layout: RedshiftTableLayout(details: details()), knowsEncodeAuto: true, user: "admin", grants: [], dependents: [
            RedshiftDependentView(ref: recent, definition: "CREATE VIEW sales.recent AS\nSELECT id, region FROM sales.orders", owner: "bob",
                                  comment: "Last week", columnComments: ["region": "Where"],
                                  grants: [RedshiftGrant(privilege: "SELECT", object: .relation(.view, recent), grantee: .everyone)]),
            RedshiftDependentView(ref: byRegion, kind: .materializedView,
                                  definition: "CREATE MATERIALIZED VIEW sales.by_region AS SELECT region, count(*) FROM sales.recent GROUP BY region",
                                  owner: "admin"),
        ])
        let plan = planner(facts, details: details(referencedBy: [
            RelationalConstraintReference(table: lines, constraint: "lines_order_fkey", columns: ["order_id"], referencedColumns: ["id"]),
        ])).plan([.alterColumn(name: "placed", draft: RelationalColumnDraft(name: "placed", type: "date"))])
        let statements = plan.statements
        let drops = [
            "DROP MATERIALIZED VIEW sales.by_region",
            "DROP VIEW sales.recent",
            "ALTER TABLE sales.lines DROP CONSTRAINT lines_order_fkey",
            "DROP TABLE sales.orders",
            "ALTER TABLE sales.puggledb_rebuild_orders RENAME TO orders",
        ]
        let start = try #require(statements.firstIndex(of: drops[0]))
        #expect(Array(statements[start..<min(start + drops.count, statements.count)]) == drops)
        let after = [
            "ALTER TABLE sales.lines ADD CONSTRAINT lines_order_fkey FOREIGN KEY (order_id) REFERENCES sales.orders (id)",
            "CREATE VIEW sales.recent AS\nSELECT id, region FROM sales.orders",
            "ALTER TABLE sales.recent OWNER TO bob",
            "COMMENT ON VIEW sales.recent IS 'Last week'",
            "COMMENT ON COLUMN sales.recent.region IS 'Where'",
            "GRANT SELECT ON TABLE sales.recent TO PUBLIC",
            "CREATE MATERIALIZED VIEW sales.by_region AS SELECT region, count(*) FROM sales.recent GROUP BY region",
        ]
        #expect(Array(statements.suffix(after.count)) == after)
        #expect(plan.runsInTransaction && !statements.contains { $0.contains("CASCADE") })
        #expect(plan.notes.contains { $0.hasPrefix("The views over it (“recent”, “by_region”) are dropped and made again") })
        #expect(plan.notes.contains("The foreign keys of “lines” that point at it are dropped and added again."))

        // A dropped key column: the other table's foreign key isn't added again, and the plan says so.
        let withoutKey = planner(facts, details: details(referencedBy: [
            RelationalConstraintReference(table: lines, constraint: "lines_order_fkey", columns: ["order_id"], referencedColumns: ["region"]),
        ])).plan([.dropColumn(name: "region"), .moveColumn(name: "placed", to: 0)])
        #expect(withoutKey.statements.contains("ALTER TABLE sales.lines DROP CONSTRAINT lines_order_fkey"))
        #expect(!withoutKey.statements.contains { $0.hasPrefix("ALTER TABLE sales.lines ADD") })
        #expect(withoutKey.notes.contains("The foreign key “lines_order_fkey” of “lines” points at a column that’s dropped, so it isn’t added again."))
    }

    @Test("Dropping the distribution key or a sort key's column rebuilds the table with the key changed, and says so")
    func droppingKeys() throws {
        let plan = planner(RedshiftRebuildFacts(layout: RedshiftTableLayout(details: details()), user: "ann", grants: [], dependents: []))
            .plan([.dropColumn(name: "customer_id"), .dropColumn(name: "placed")])
        #expect(plan.requiresRebuild)
        #expect(plan.statements.first == "CREATE TABLE sales.puggledb_rebuild_orders (\n  id bigint GENERATED BY DEFAULT AS IDENTITY(1, 1) ENCODE AZ64 NOT NULL,"
            + "\n  region character varying(20) ENCODE LZO\n)\nDISTSTYLE AUTO\nSORTKEY AUTO")
        #expect(plan.notes.contains("“customer_id” was the distribution key, so the table gets AUTO distribution."))
        #expect(plan.notes.contains("“placed” was the sort key, so the table gets an AUTO sort key."))
        #expect(plan.statements[1] == "INSERT INTO sales.puggledb_rebuild_orders (id, region)\nSELECT id, region\nFROM sales.orders")

        // A table without a sort key keeps none: CREATE TABLE would give it AUTO.
        var unsorted = try #require(RedshiftTableLayout(details: details()))
        unsorted.sortKey = .none
        let kept = planner(RedshiftRebuildFacts(layout: unsorted, knowsEncodeAuto: true, user: "ann", grants: [], dependents: []))
            .plan([.moveColumn(name: "placed", to: 0)])
        #expect(kept.statements.first?.hasSuffix("\n)\nDISTSTYLE KEY DISTKEY (customer_id)") == true)
        #expect(kept.statements[1] == "ALTER TABLE sales.puggledb_rebuild_orders ALTER SORTKEY NONE")
    }

    @Test("What Redshift can't do is refused in a sentence, with nothing to run")
    func refusals() {
        let refused: [(RelationalTableEdit, String)] = [
            (.addConstraint(RelationalConstraintDraft(name: "positive", kind: .check, columns: ["id"], expression: "id > 0")),
             "Redshift has no CHECK constraints, so this one can’t be added."),
            (.addIndex(RelationalIndexDraft(name: "orders_region", keys: [RelationalIndexKey(column: "region")])),
             "Redshift has no indexes: a table’s sort key keeps its rows in order. Change it in Storage."),
            (.addColumn(RelationalColumnDraft(name: "total", type: "integer", computedExpression: "id * 2")),
             "Redshift has no computed columns: “total” can have a default instead."),
            (.addColumn(RelationalColumnDraft(name: "code", type: "varchar(5)", collation: "en_US")),
             "A Redshift column’s collation is CASE_SENSITIVE or CASE_INSENSITIVE, not “en_US”."),
            (.dropColumn(name: "missing"), "The table has no column “missing”."),
            (.alterColumn(name: "region", draft: RelationalColumnDraft(name: "region", type: "varchar(20)", identity: RelationalColumnDraft.Identity())),
             "“region” is varchar(20): only an INTEGER or BIGINT column can be an identity column."),
        ]
        for (edit, message) in refused {
            let plan = planner().plan([edit])
            #expect(plan.statements.isEmpty && plan.notes == [message], "\(edit)")
        }
        let view = RelationalTableDetails(object: RelationalObject(ref: orders, kind: .view), columns: details().columns)
        let viewPlan = RedshiftTablePlanner(details: view, dialect: RedshiftDialect()).plan([.dropColumn(name: "region")])
        #expect(viewPlan.statements.isEmpty && viewPlan.notes == ["“orders” is a view: change its query with CREATE OR REPLACE VIEW in a console."])
        #expect(RedshiftTablePlanner(details: view, dialect: RedshiftDialect()).plan([.setComment(column: "region", text: "Where")]).statements
            == ["COMMENT ON COLUMN sales.orders.region IS 'Where'"])
        let external = RelationalTableDetails(object: RelationalObject(ref: orders, kind: .externalTable), columns: details().columns)
        #expect(RedshiftTablePlanner(details: external, dialect: RedshiftDialect()).plan([.dropColumn(name: "region")]).statements.isEmpty)
        let temporary = RedshiftTablePlanner(details: details(), dialect: RedshiftDialect(), facts: RedshiftRebuildFacts(isTemporary: true))
        #expect(temporary.plan([.moveColumn(name: "placed", to: 0)]).notes
            == ["“orders” is a temporary table, which only the session that made it sees: make this change with SQL in that session’s console."])
        #expect(temporary.plan([.renameColumn(name: "region", to: "area")]).statements == ["ALTER TABLE sales.orders RENAME COLUMN region TO area"])
    }

    @Test("An import's widening is a deep copy that runs inside the import's own transaction, on a table it made, keeping the other columns and their order")
    func importWidening() {
        // The details an import gives: the columns it made, by name, type and nullability.
        let people = RelationalObjectRef(database: "dev", schema: "public", name: "people")
        let infos = [
            RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "integer", category: .integer)),
            RelationalColumnInfo(name: "name", position: 2, type: RelationalColumnType(name: "varchar(10)", category: .text)),
            RelationalColumnInfo(name: "born", position: 3, type: RelationalColumnType(name: "date", category: .date)),
        ]
        let details = RelationalTableDetails(object: RelationalObject(ref: people, kind: .table), columns: infos)
        let dialect = RedshiftDialect()
        let statements = dialect.alterColumn(infos[1], to: RelationalColumnDraft(name: "name", type: "varchar(65535)", isNullable: true), in: details)
        #expect(statements == [
            "CREATE TABLE public.puggledb_rebuild_people (\n  id integer,\n  name varchar(65535),\n  born date\n)\nDISTSTYLE AUTO\nSORTKEY AUTO\nENCODE AUTO",
            "INSERT INTO public.puggledb_rebuild_people (id, name, born)\nSELECT id, name, born\nFROM public.people",
            "DROP TABLE public.people",
            "ALTER TABLE public.puggledb_rebuild_people RENAME TO people",
        ])
        // Nothing that runs only outside a transaction block, or that commits the one it's in.
        #expect(!RedshiftDDLTransactions.mustRunOneAtATime(statements))
        #expect(!statements.contains { RedshiftDDLTransactions.runsAlone($0) || RedshiftDDLTransactions.commitsOnItsOwn($0) })

        // Another type: the values are cast as they're copied.
        let number = dialect.alterColumn(infos[0], to: RelationalColumnDraft(name: "id", type: "bigint", isNullable: true), in: details)
        #expect(number.count == 4 && number[1] == "INSERT INTO public.puggledb_rebuild_people (id, name, born)\nSELECT CAST(id AS bigint), name, born\nFROM public.people")
        let text = dialect.alterColumn(infos[2], to: RelationalColumnDraft(name: "born", type: "varchar(256)", isNullable: true), in: details)
        #expect(text[0].contains("\n  born varchar(256)\n") && text[1].contains("SELECT id, name, CAST(born AS varchar(256))"))
    }

    @Test("The plan that runs reads what the details don't say first: the layout, the grants, the views over the table and its identity's values")
    func readsFacts() async throws {
        let recent = RelationalObjectRef(database: "dev", schema: "sales", name: "recent")
        let viewColumns = ["view_schema", "view_name", "view_owner", "used_schema", "used_name"]
        let session = ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), user: "admin", defaultDatabase: "dev") { sql, _, _ in
            if sql.contains("AS view_schema") {
                return Scripted.resultSet(viewColumns, sql.contains("'orders'") ? [["sales", "recent", "bob", "sales", "orders"]] : [])
            }
            if sql == "SELECT MIN(id), MAX(id) FROM sales.orders" { return Scripted.resultSet(["min", "max"], [["1", "41"]]) }
            if sql == RedshiftHealthAccess.sql { return Scripted.resultSet(["usename", "usesuper"], [["admin", "t"]]) }
            return [.message(Scripted.error("Not scripted: \(sql)"))]
        }
        let view = RelationalTableDetails(object: RelationalObject(ref: recent, kind: .view, owner: "bob", comment: "Last week"), columns: [])
        let sources = RedshiftDDLSources(definition: { target, _ in
            target.name == "recent" ? "CREATE OR REPLACE VIEW sales.recent AS SELECT id FROM sales.orders" : Self.shown
        }, details: { ref, _ in
            guard ref.name == "recent" else { throw DatabaseError.configuration(message: "No details of \(ref.name)") }
            return view
        }, grants: { object, _ in
            object.name == "orders" ? [RedshiftGrant(privilege: "SELECT", object: object, grantee: .group("analysts"))] : []
        })
        let edits: [RelationalTableEdit] = [.alterColumn(name: "placed", draft: RelationalColumnDraft(name: "placed", type: "date"))]
        let plan = try await RedshiftTablePlanner.plan(edits, for: details(definition: nil), dialect: RedshiftDialect(), session: session, sources: sources)
        #expect(plan.requiresRebuild && plan.runsInTransaction)
        #expect(plan.statements.first == """
            CREATE TABLE sales.puggledb_rebuild_orders (
              id bigint GENERATED BY DEFAULT AS IDENTITY(42, 1) ENCODE AZ64 NOT NULL,
              customer_id integer ENCODE AZ64,
              region character varying(20) ENCODE LZO,
              placed date ENCODE RAW
            )
            DISTSTYLE KEY DISTKEY (customer_id)
            COMPOUND SORTKEY (placed)
            ENCODE AUTO
            """)
        let views = ["DROP VIEW sales.recent", "CREATE OR REPLACE VIEW sales.recent AS SELECT id FROM sales.orders", "ALTER TABLE sales.recent OWNER TO bob",
                     "COMMENT ON VIEW sales.recent IS 'Last week'"]
        #expect(views.allSatisfy(plan.statements.contains), "\(plan.statements)")
        #expect(plan.statements.contains("GRANT SELECT ON TABLE sales.orders TO GROUP analysts"))
        #expect(plan.notes.contains("Redshift doesn’t say whether “orders” has ENCODE AUTO, so the copy has it, as new tables do, starting with the encodings its "
            + "columns have now."))
        #expect(plan.acknowledgment == nil)
        #expect(session.sentSQL.count == 4)

        // A change made in place reads nothing: the layout comes with the details.
        let quiet = ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect()) { sql, _, _ in [.message(Scripted.error("Not scripted: \(sql)"))] }
        let renamed = try await RedshiftTablePlanner.plan([.renameColumn(name: "region", to: "area")], for: details(), dialect: RedshiftDialect(),
                                                          session: quiet, sources: sources)
        #expect(renamed.statements == ["ALTER TABLE sales.orders RENAME COLUMN region TO area"] && quiet.sentSQL.isEmpty)

        // A view over the table that can't be read stops the plan, rather than losing the view.
        var blind = sources
        blind.details = { ref, _ in throw DatabaseError.configuration(message: "permission denied for relation \(ref.name).") }
        await #expect(throws: DatabaseError.configuration(message: "“orders” can’t be rebuilt safely: the view “recent” over it couldn’t be read "
            + "(permission denied for relation recent).")) {
            try await RedshiftTablePlanner.plan(edits, for: self.details(), dialect: RedshiftDialect(), session: session, sources: blind)
        }
    }

    @Test("A rebuild asks someone who isn't a superuser, or can't be told to be one, to accept that grants SHOW GRANTS doesn't list to them aren't given back; a superuser's asks nothing")
    func grantsAcknowledgment() async throws {
        let sources = RedshiftDDLSources(definition: { _, _ in Self.shown }, details: { ref, _ in
            throw DatabaseError.configuration(message: "No details of \(ref.name)")
        }, grants: { object, _ in [RedshiftGrant(privilege: "SELECT", object: object, grantee: .user("puggle_limited"))] })
        let edits: [RelationalTableEdit] = [.alterColumn(name: "placed", draft: RelationalColumnDraft(name: "placed", type: "date"))]
        func plan(superuser: String?) async throws -> RelationalChangePlan {
            let session = ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), user: "admin", defaultDatabase: "dev") { sql, _, _ in
                if sql.contains("AS view_schema") { return Scripted.resultSet(["view_schema", "view_name", "view_owner", "used_schema", "used_name"], []) }
                if sql.hasPrefix("SELECT MIN(") { return Scripted.resultSet(["min", "max"], [["1", "41"]]) }
                if sql == RedshiftHealthAccess.sql, let superuser { return Scripted.resultSet(["usename", "usesuper"], [["admin", superuser]]) }
                return [.message(Scripted.error("Not scripted: \(sql)"))]
            }
            return try await RedshiftTablePlanner.plan(edits, for: details(definition: nil), dialect: RedshiftDialect(), session: session, sources: sources)
        }
        let superuser = try await plan(superuser: "t")
        #expect(superuser.requiresRebuild && superuser.acknowledgment == nil)
        #expect(superuser.statements.contains("GRANT SELECT ON TABLE sales.orders TO puggle_limited"), "\(superuser.statements)")
        let other = try await plan(superuser: "f")
        #expect(other.acknowledgment == "Grants that SHOW GRANTS doesn’t list to you won’t be given back.")
        #expect(other.statements == superuser.statements)
        #expect(try await plan(superuser: nil).acknowledgment == RedshiftTablePlanner.grantsAcknowledgment)

        // A change made in place drops no grants, so it asks nothing.
        let quiet = ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect()) { sql, _, _ in [.message(Scripted.error("Not scripted: \(sql)"))] }
        let renamed = try await RedshiftTablePlanner.plan([.renameColumn(name: "region", to: "area")], for: details(), dialect: RedshiftDialect(),
                                                          session: quiet, sources: sources)
        #expect(!renamed.requiresRebuild && renamed.acknowledgment == nil)
    }
}
