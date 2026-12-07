import Foundation
import Testing
@testable import PuggleDBKit

/// Structure changes against the local Redshift stand-in, through the real connector, with the table's details from
/// the catalog reader as the structure tab gets them: changes made in place, each its own ALTER TABLE in one
/// transaction; a VARCHAR made longer on its own, which Redshift refuses inside a transaction block; the layout changed
/// in place; the deep-copy rebuild, which keeps the column order, the rows, the identity's numbering, the layout, the
/// owner, the comments, the grants (given back through the access area's writer), other tables' foreign keys and the
/// views over the table; an import's widening, a deep copy run inside the import's open transaction; and a schema's
/// disk quota, set, changed and lifted.
///
/// Each test works in a schema of its own that puggle owns, with a group of its own, both dropped after. Runs only
/// through rs-run.sh (`RedshiftLive`).
@Suite("Live: Redshift DDL", .serialized, .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(3)))
struct RedshiftDDLLiveTests {
    /// A session signed in to the stand-in's cluster as `user`, over TLS checked against the run's CA.
    static func session(user: String = "puggle") async throws -> any RedshiftSession {
        let parts = try #require(RedshiftLive.parts())
        let ca = try #require(RedshiftLive.caPEM)
        let profile = RedshiftProfile(name: "Live DDL", host: parts.host, port: parts.port, database: parts.database, user: user, authentication: .password,
                                      tls: TLSSettings(caCertificate: CACertificate(fileName: "standin-ca.pem", pem: ca)))
        let password = user == parts.user ? parts.password : try #require(RedshiftLive.password(of: user))
        return try await RedshiftConnector(appVersion: "test").open(profile, secrets: ConnectionSecrets(password: password))
    }

    /// Where a test works: puggle's session and the admin's, the schema puggle owns and the group.
    struct Place {
        let session: any RedshiftSession
        let admin: any RedshiftSession
        let schema: String
        let group: String

        var database: String { session.defaultDatabase }

        /// The dialect a session writes with, as the window gets it from the connector.
        static func dialect(of session: any RelationalSession) -> RedshiftDialect {
            session.dialect as? RedshiftDialect ?? RedshiftDialect()
        }

        func ref(_ name: String) -> RelationalObjectRef {
            RelationalObjectRef(database: database, schema: schema, name: name)
        }

        /// `schema.name`.
        func qualified(_ name: String) -> String {
            schema + "." + name
        }
    }

    /// Runs `body` in a schema of its own, owned by puggle, with a group of its own; the admin drops both after.
    static func withPlace(_ body: (Place) async throws -> Void) async throws {
        try await RedshiftLive.withOverrides {
            let admin = try await Self.session(user: "puggle_admin")
            let suffix = String(UInt32.random(in: 1...UInt32.max))
            let schema = "ddl_live_" + suffix
            let group = "ddl_live_readers_" + suffix
            var owner: (any RedshiftSession)?
            do {
                try await Self.run(admin, "CREATE SCHEMA \(schema) AUTHORIZATION puggle; CREATE GROUP \(group)")
                let signedIn = try await Self.session()
                owner = signedIn
                try await body(Place(session: signedIn, admin: admin, schema: schema, group: group))
            } catch {
                await Self.cleanUp(admin: admin, owner: owner, schema: schema, group: group)
                throw error
            }
            await Self.cleanUp(admin: admin, owner: owner, schema: schema, group: group)
        }
    }

    /// Signs puggle out, and drops the test's schema and group as the admin.
    static func cleanUp(admin: any RedshiftSession, owner: (any RedshiftSession)?, schema: String, group: String) async {
        if let owner { await owner.disconnect() }
        try? await run(admin, "DROP SCHEMA \(schema) CASCADE")
        try? await run(admin, "DROP GROUP \(group)")
        await admin.disconnect()
    }

    // MARK: Running and reading

    /// Runs statements one at a time, each in autocommit, failing with the server's words.
    static func run(_ session: any RelationalSession, _ script: String) async throws {
        for statement in script.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !statement.isEmpty {
            _ = try await session.execute(statement, in: session.defaultDatabase)
        }
    }

    /// Runs a plan as the change sheet does: its statements together in one transaction (BEGIN, each statement, COMMIT,
    /// on one connection), else one at a time in autocommit.
    static func apply(_ plan: RelationalChangePlan, session: any RelationalSession) async throws {
        let connection = try await session.openConnection(to: session.defaultDatabase)
        do {
            let together = plan.runsInTransaction && plan.statements.count > 1
            if together { _ = try await connection.execute("BEGIN") }
            for statement in plan.statements { _ = try await connection.execute(statement) }
            if together { _ = try await connection.execute("COMMIT") }
        } catch {
            if await connection.transactionStatus != .idle { _ = try? await connection.execute("ROLLBACK") }
            await connection.close()
            throw error
        }
        await connection.close()
    }

    /// A query's rows, as text.
    static func rows(_ session: any RelationalSession, _ sql: String) async throws -> [[String?]] {
        try await session.query(sql, in: session.defaultDatabase).rows
    }

    /// A table's columns in order, each with its type and a character type's length, from information_schema.
    static func columns(_ name: String, _ place: Place) async throws -> [[String?]] {
        try await rows(place.session, """
            SELECT column_name, data_type, character_maximum_length FROM information_schema.columns
            WHERE table_schema = '\(place.schema)' AND table_name = '\(name)' ORDER BY ordinal_position
            """)
    }

    /// A table's or view's comments: the object's own (0) and its columns' (their numbers), from pg_description.
    static func comments(_ name: String, _ place: Place) async throws -> [[String?]] {
        try await rows(place.session, """
            SELECT d.objsubid, d.description FROM pg_catalog.pg_description AS d JOIN pg_catalog.pg_class AS c ON c.oid = d.objoid
            JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace WHERE n.nspname = '\(place.schema)' AND c.relname = '\(name)' ORDER BY d.objsubid
            """)
    }

    /// A table's keys, by name: PRIMARY KEY, UNIQUE, FOREIGN KEY.
    static func keys(_ name: String, _ place: Place) async throws -> [[String?]] {
        try await rows(place.session, """
            SELECT constraint_name, constraint_type FROM information_schema.table_constraints
            WHERE table_schema = '\(place.schema)' AND table_name = '\(name)' AND constraint_type IN ('PRIMARY KEY', 'UNIQUE', 'FOREIGN KEY')
            ORDER BY constraint_name
            """)
    }

    /// Whether a user may read a table or view.
    static func canSelect(_ user: String, _ name: String, _ place: Place) async throws -> Bool {
        let value = try await rows(place.session, "SELECT has_table_privilege('\(user)', '\(place.qualified(name))', 'select')").first?.first ?? nil
        return ["t", "true"].contains(value?.lowercased() ?? "")
    }

    /// A table's grants as the access area reads them, each as `kind name privilege column grant-option`, sorted.
    static func grants(on name: String, _ place: Place) async throws -> [String] {
        try await RedshiftGrantCatalog.grants(on: .table(place.ref(name)), session: place.admin).map { grant in
            [grant.grantee.kind.rawValue, grant.grantee.name, grant.privilege, grant.column ?? "-", grant.grantOption ? "with grant option" : "-"].joined(separator: " ")
        }.sorted()
    }

    /// The table's layout as the structure tab reads it: the catalog's details (SVV_TABLE_INFO among them, which shows a
    /// superuser) and SHOW TABLE's text.
    static func layout(_ name: String, _ place: Place) async throws -> RedshiftTableLayout? {
        let details = try await Place.dialect(of: place.admin).catalog.details(of: place.ref(name), session: place.admin)
        return RedshiftTablePlanner.layout(of: details)
    }

    // MARK: In place

    @Test("Changes Redshift makes in place run as one ALTER TABLE each, in one transaction, from the catalog's details: a column added with a default, one renamed, one dropped, comments and a primary key; the rows stay")
    func inPlace() async throws {
        try await Self.withPlace { place in
            let orders = place.ref("orders")
            try await Self.run(place.session, """
                CREATE TABLE \(place.qualified("orders")) (id integer NOT NULL, region varchar(20), note varchar(10));
                INSERT INTO \(place.qualified("orders")) VALUES (1, 'north', 'a'), (2, 'south', NULL)
                """)
            let dialect = Place.dialect(of: place.session)
            let details = try await dialect.catalog.details(of: orders, session: place.session)
            let plan = try await RedshiftTablePlanner.plan([
                .addColumn(RelationalColumnDraft(name: "status", type: "varchar(10)", isNullable: false, defaultExpression: "'open'")),
                .renameColumn(name: "region", to: "ship_region"),
                .dropColumn(name: "note"),
                .setComment(column: nil, text: "Orders, one row each"),
                .setComment(column: "id", text: "The order's number"),
                .addConstraint(RelationalConstraintDraft(name: "orders_pkey", kind: .primaryKey, columns: ["id"])),
            ], for: details, dialect: dialect, session: place.session)
            #expect(!plan.requiresRebuild && plan.runsInTransaction, "\(plan.statements) \(plan.notes)")
            #expect(plan.statements.count == 6 && plan.statements.allSatisfy { $0.hasPrefix("ALTER TABLE ") || $0.hasPrefix("COMMENT ON ") }, "\(plan.statements)")
            try await Self.apply(plan, session: place.session)

            #expect(try await Self.columns("orders", place).map { $0.first ?? nil } == ["id", "ship_region", "status"])
            #expect(try await Self.rows(place.session, "SELECT id, ship_region, status FROM \(place.qualified("orders")) ORDER BY id")
                == [["1", "north", "open"], ["2", "south", "open"]])
            #expect(try await Self.comments("orders", place) == [["0", "Orders, one row each"], ["1", "The order's number"]])
            #expect(try await Self.keys("orders", place) == [["orders_pkey", "PRIMARY KEY"]])
        }
    }

    @Test("A VARCHAR made longer runs on its own, outside a transaction, and keeps the rows: Redshift refuses the same ALTER inside a transaction block")
    func widening() async throws {
        try await Self.withPlace { place in
            let notes = place.ref("notes")
            try await Self.run(place.session, """
                CREATE TABLE \(place.qualified("notes")) (id integer NOT NULL, body varchar(20));
                INSERT INTO \(place.qualified("notes")) VALUES (1, 'short')
                """)
            let dialect = Place.dialect(of: place.session)
            let details = try await dialect.catalog.details(of: notes, session: place.session)
            // The structure tab's draft of the column, longer.
            var body = RedshiftTablePlanner.draft(of: try #require(details.columns.first { $0.name == "body" }))
            body.type = "varchar(40)"
            let plan = try await RedshiftTablePlanner.plan([.alterColumn(name: "body", draft: body)], for: details, dialect: dialect, session: place.session)
            #expect(plan.statements == ["ALTER TABLE \(place.qualified("notes")) ALTER COLUMN body TYPE varchar(40)"], "\(plan.notes)")
            #expect(!plan.runsInTransaction && !plan.requiresRebuild)

            // Inside a transaction block, Redshift refuses it in its own words.
            let connection = try await place.session.openConnection(to: place.database)
            _ = try await connection.execute("BEGIN")
            do {
                _ = try await connection.execute(plan.statements[0])
                Issue.record("The stand-in ran a column's type change inside a transaction block.")
            } catch let error as any RelationalServerError {
                #expect(error.serverMessage.code == "25001", "\(error.serverMessage)")
                #expect(error.serverMessage.message.contains("cannot run inside a transaction block"), "\(error.serverMessage.message)")
            }
            _ = try? await connection.execute("ROLLBACK")
            await connection.close()

            try await Self.apply(plan, session: place.session)
            #expect(try await Self.columns("notes", place) == [["id", "integer", nil], ["body", "character varying", "40"]])
            try await Self.run(place.session, "INSERT INTO \(place.qualified("notes")) VALUES (2, '\(String(repeating: "x", count: 40))')")
            #expect(try await Self.rows(place.session, "SELECT id, length(body) FROM \(place.qualified("notes")) ORDER BY id") == [["1", "5"], ["2", "40"]])
        }
    }

    @Test("The layout changes in place, a statement at a time and in one transaction: distribution, distribution key, sort key, encodings and ENCODE AUTO, read back from the catalog")
    func layoutInPlace() async throws {
        try await Self.withPlace { place in
            let events = place.ref("events")
            try await Self.run(place.session, """
                CREATE TABLE \(place.qualified("events")) (id integer NOT NULL, kind varchar(20), at timestamp) DISTSTYLE EVEN SORTKEY (at);
                INSERT INTO \(place.qualified("events")) VALUES (1, 'open', '2026-01-01 00:00:00'), (2, 'close', '2026-01-02 00:00:00')
                """)
            let alter = RedshiftTableAlter(events, dialect: Place.dialect(of: place.session))
            func step(_ statement: String?) async throws -> RedshiftTableLayout? {
                let statement = try #require(statement)
                try await Self.apply(RelationalChangePlan(statements: [statement], requiresRebuild: false, notes: [], runsInTransaction: true), session: place.session)
                return try await Self.layout("events", place)
            }

            let start = try #require(try await Self.layout("events", place))
            #expect(start.distribution == .even && start.sortKey == .compound(["at"]), "\(start)")
            #expect(try await step(alter.distribution(.key("id")))?.distribution == .key("id"))
            #expect(try await step(alter.distributionKey("kind"))?.distribution == .key("kind"))
            let both = try #require(try await step(alter.sortKeyAndDistribution(.compound(["id", "at"]), .all)))
            #expect(both.sortKey == .compound(["id", "at"]) && both.distribution == .all, "\(both)")
            #expect(try await step(alter.sortKey(.none))?.sortKey == RedshiftSortKey.none)
            let encoded = try #require(try await step(alter.encoding("kind", .zstd)))
            #expect(encoded.encoding(of: "kind") == .zstd && !encoded.encodesAutomatically, "\(encoded)")
            let automatic = try await step(alter.encodeAutomatically())
            #expect(automatic?.encodesAutomatically == true, "\(String(describing: automatic))")
            #expect(try await step(alter.distribution(.auto))?.distribution == .auto)
            #expect(try await step(alter.sortKey(.auto))?.sortKey == .auto)

            // Several changes at once, as a setting's choice makes them, in one transaction.
            let current = try #require(try await Self.layout("events", place))
            var wanted = current
            wanted.sortKey = .compound(["at"])
            wanted.distribution = .key("id")
            wanted.encodings = ["kind": .lzo, "id": .az64]
            wanted.encodesAutomatically = false
            let statements = try #require(alter.layoutChanges(from: current, to: wanted))
            #expect(statements.count == 2, "\(statements)")
            try await Self.apply(RelationalChangePlan(statements: statements, requiresRebuild: false, notes: [], runsInTransaction: true), session: place.session)
            let changed = try #require(try await Self.layout("events", place))
            #expect(changed.sortKey == .compound(["at"]) && changed.distribution == .key("id"), "\(changed)")
            #expect(changed.encoding(of: "kind") == .lzo && changed.encoding(of: "id") == .az64 && !changed.encodesAutomatically, "\(changed)")
            #expect(try await Self.rows(place.session, "SELECT count(*) FROM \(place.qualified("events"))") == [["2"]])
        }
    }

    // MARK: The rebuild

    @Test("A rebuild by the admin keeps the new column order, the rows, the identity's numbering, the layout, puggle as owner, the comments, the grants, the foreign key that points at it and the view over it, in one transaction")
    func rebuild() async throws {
        try await Self.withPlace { place in
            let orders = place.ref("orders")
            let table = place.qualified("orders")
            try await Self.run(place.session, """
                CREATE TABLE \(table) (id bigint IDENTITY(1, 1) NOT NULL, customer_id integer NOT NULL, region varchar(20) ENCODE lzo, placed timestamp,
                    PRIMARY KEY (id)) DISTSTYLE KEY DISTKEY (customer_id) COMPOUND SORTKEY (placed);
                INSERT INTO \(table) (customer_id, region, placed) VALUES (10, 'north', '2026-01-02 03:04:05'), (20, 'south', '2026-02-03 04:05:06'),
                    (30, NULL, '2026-03-04 05:06:07');
                CREATE TABLE \(place.qualified("lines")) (order_id bigint REFERENCES \(table) (id), qty integer);
                COMMENT ON TABLE \(table) IS 'Every order';
                COMMENT ON COLUMN \(table).region IS 'Where it ships';
                GRANT SELECT ON \(table) TO puggle_limited;
                GRANT SELECT, INSERT ON \(table) TO GROUP \(place.group);
                CREATE VIEW \(place.qualified("recent")) AS SELECT id, region FROM \(table) WHERE placed > '2026-01-15';
                GRANT SELECT ON \(place.qualified("recent")) TO puggle_limited
                """)
            let rowsBefore = try await Self.rows(place.session, "SELECT id, placed, customer_id, region FROM \(table) ORDER BY customer_id")
            let highest = rowsBefore.compactMap { $0.first.flatMap { $0 }.flatMap { Int64($0) } }.max() ?? 0
            let grantsBefore = try await Self.grants(on: "orders", place)
            let layoutBefore = try #require(try await Self.layout("orders", place))
            let foreignKeys = try await Self.keys("lines", place)
            #expect(foreignKeys.count == 1 && foreignKeys.first?.last == "FOREIGN KEY", "\(foreignKeys)")

            // The admin moves `placed` second and makes `customer_id` a bigint: a rebuild.
            let dialect = Place.dialect(of: place.admin)
            let details = try await dialect.catalog.details(of: orders, session: place.admin)
            var customer = RedshiftTablePlanner.draft(of: try #require(details.columns.first { $0.name == "customer_id" }))
            customer.type = "bigint"
            let edits: [RelationalTableEdit] = [.moveColumn(name: "placed", to: 1), .alterColumn(name: "customer_id", draft: customer)]
            let plan = try await RedshiftTablePlanner.plan(edits, for: details, dialect: dialect, session: place.admin)
            #expect(plan.requiresRebuild && plan.runsInTransaction, "\(plan.notes)")
            // puggle owns the table but isn't a superuser, so its rebuild would ask it to accept that grants SHOW GRANTS doesn't list to it
            // aren't given back; the admin's asks nothing.
            let owners = Place.dialect(of: place.session)
            let asOwner = try await RedshiftTablePlanner.plan(edits, for: try await owners.catalog.details(of: orders, session: place.session), dialect: owners,
                                                              session: place.session)
            #expect(asOwner.acknowledgment == RedshiftTablePlanner.grantsAcknowledgment && plan.acknowledgment == nil,
                    "\(asOwner.acknowledgment ?? "nil") \(plan.acknowledgment ?? "nil")")
            #expect(!plan.statements.contains { $0.uppercased().hasPrefix("TRUNCATE") })
            #expect(plan.statements.contains("ALTER TABLE \(table) OWNER TO puggle"), "\(plan.statements)")
            #expect(!plan.notes.contains { $0.contains("couldn’t be read") }, "\(plan.notes)")
            try await Self.apply(plan, session: place.admin)

            #expect(try await Self.columns("orders", place).map { [$0[0], $0[1]] }
                == [["id", "bigint"], ["placed", "timestamp without time zone"], ["customer_id", "bigint"], ["region", "character varying"]])
            #expect(try await Self.rows(place.session, "SELECT id, placed, customer_id, region FROM \(table) ORDER BY customer_id") == rowsBefore)
            try await Self.run(place.session, "INSERT INTO \(table) (placed, customer_id, region) VALUES ('2026-04-05 06:07:08', 40, 'east')")
            let next = try await Self.rows(place.session, "SELECT id FROM \(table) WHERE customer_id = 40").first?.first ?? nil
            #expect((next.flatMap { Int64($0) } ?? 0) > highest, "\(String(describing: next)) after \(highest)")

            #expect(try await Self.layout("orders", place) == layoutBefore)
            #expect(try await Self.rows(place.session, "SELECT tableowner FROM pg_catalog.pg_tables WHERE schemaname = '\(place.schema)' AND tablename = 'orders'")
                == [["puggle"]])
            #expect(try await Self.comments("orders", place).map { $0.last ?? nil } == ["Every order", "Where it ships"])
            #expect(try await Self.grants(on: "orders", place) == grantsBefore)
            #expect(try await Self.canSelect("puggle_limited", "orders", place))
            #expect(try await Self.keys("orders", place).map { $0.last ?? nil } == ["PRIMARY KEY"])
            #expect(try await Self.keys("lines", place) == foreignKeys)

            // The view reads the new table: the two rows placed after January 15, and the one added since the rebuild.
            let recentRows = try await Self.rows(place.session, "SELECT count(*) FROM \(place.qualified("recent"))")
            #expect(recentRows == [["3"]], "\(recentRows) \(plan.statements)")
            #expect(try await Self.rows(place.session, "SELECT viewowner FROM pg_catalog.pg_views WHERE schemaname = '\(place.schema)' AND viewname = 'recent'")
                == [["puggle"]])
            #expect(try await Self.canSelect("puggle_limited", "recent", place))
            #expect(try await Self.rows(place.session, """
                SELECT count(*) FROM pg_catalog.pg_tables WHERE schemaname = '\(place.schema)' AND tablename LIKE '\(RedshiftTablePlanner.rebuildPrefix)%'
                """) == [["0"]])
        }
    }

    @Test("An import's widening is a deep copy that runs inside the import's open transaction, where ALTER COLUMN … TYPE can't: the rows sent before it and after it are kept")
    func wideningInsideATransaction() async throws {
        try await Self.withPlace { place in
            let imported = place.ref("imported")
            try await Self.run(place.session, "CREATE TABLE \(place.qualified("imported")) (code varchar(5), amount integer)")
            let dialect = Place.dialect(of: place.session)
            let read = try await dialect.catalog.details(of: imported, session: place.session)
            // What the import knows of the table: its columns.
            let details = RelationalTableDetails(object: RelationalObject(ref: imported, kind: .table), columns: read.columns)
            let code = try #require(read.columns.first { $0.name == "code" })
            let statements = dialect.alterColumn(code, to: RelationalColumnDraft(name: "code", type: "varchar(20)"), in: details)
            #expect(!statements.contains { $0.uppercased().contains(" TYPE ") }, "\(statements)")

            let connection = try await place.session.openConnection(to: place.database)
            do {
                _ = try await connection.execute("BEGIN")
                _ = try await connection.execute("INSERT INTO \(place.qualified("imported")) VALUES ('abc', 1)")
                for statement in statements { _ = try await connection.execute(statement) }
                #expect(await connection.transactionStatus == .inTransaction)
                _ = try await connection.execute("INSERT INTO \(place.qualified("imported")) VALUES ('abcdefghijklmnop', 2)")
                _ = try await connection.execute("COMMIT")
            } catch {
                _ = try? await connection.execute("ROLLBACK")
                await connection.close()
                throw error
            }
            await connection.close()

            #expect(try await Self.columns("imported", place) == [["code", "character varying", "20"], ["amount", "integer", nil]])
            #expect(try await Self.rows(place.session, "SELECT code, amount FROM \(place.qualified("imported")) ORDER BY amount")
                == [["abc", "1"], ["abcdefghijklmnop", "2"]])
        }
    }

    // MARK: Schemas

    @Test("A schema's quota is set with CREATE SCHEMA … QUOTA and changed with ALTER SCHEMA … QUOTA, as Schema Quota… writes it in TB, GB and MB, then lifted with UNLIMITED, as SVV_SCHEMA_QUOTA_STATE shows")
    func quotas() async throws {
        try await RedshiftLive.withOverrides {
            let admin = try await Self.session(user: "puggle_admin")
            let schema = "ddl_live_quota_" + String(UInt32.random(in: 1...UInt32.max))
            let names = RedshiftDDLNames(Place.dialect(of: admin))
            /// The schema's quota in megabytes, as SVV_SCHEMA_QUOTA_STATE shows it; nil without a row.
            func quota() async throws -> String?? {
                try await Self.rows(admin, "SELECT quota FROM pg_catalog.svv_schema_quota_state WHERE TRIM(schema_name) = '\(schema)'").first?.first
            }
            do {
                // New Schema… with a quota, as the admin, for puggle.
                let fifty = try #require(RedshiftSchemaDDL.Quota("50 GB"))
                try await Self.run(admin, RedshiftSchemaDDL.create(schema, owner: "puggle", quota: fifty, names: names))
                #expect(try await quota() == "51200")
                #expect(try await Self.rows(admin, "SELECT pg_get_userbyid(nspowner) FROM pg_catalog.pg_namespace WHERE nspname = '\(schema)'") == [["puggle"]])

                // Schema Quota…, typed as a person types it.
                for (typed, megabytes) in [("2 TB", "2097152"), ("512 mb", "512")] {
                    let typedQuota = try #require(RedshiftSchemaDDL.Quota(typed))
                    try await Self.run(admin, RedshiftSchemaDDL.quota(typedQuota, on: schema, names: names))
                    #expect(try await quota() == megabytes, "\(typed)")
                }

                // UNLIMITED lifts it: no row, or a row without a limit.
                try await Self.run(admin, RedshiftSchemaDDL.quota(.unlimited, on: schema, names: names))
                let lifted = try await quota()
                let limit = lifted.flatMap { $0 }.flatMap { Int($0) }
                #expect(limit.map { $0 <= 0 } ?? true, "\(String(describing: lifted))")
            } catch {
                try? await Self.run(admin, "DROP SCHEMA \(schema) CASCADE")
                await admin.disconnect()
                throw error
            }
            try? await Self.run(admin, "DROP SCHEMA \(schema) CASCADE")
            await admin.disconnect()
        }
    }
}
