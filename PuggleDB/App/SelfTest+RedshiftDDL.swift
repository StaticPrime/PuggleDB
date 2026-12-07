#if DEBUG
import AppKit
import PuggleDBKit

/// The DDL area's checks: how structure changes run (each on its own where Redshift won't run them in a transaction),
/// the structure tab's plans and Storage settings, a rebuild run in the made-up account, and Schema Quota….
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift ddl".
    static func checkRedshiftDDL(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        guard let dialect = open.dialect as? RedshiftDialect, let session = open.session, let runner = RelationalConnectionChangeRunner(open) else {
            check("redshift ddl: the made-up account's connection has Redshift's dialect", false)
            return
        }
        check("redshift ddl: Redshift plans the structure tab's changes, says which statements run on their own, and empties linked tables",
              open.dialect is any RelationalStructureDialect && open.dialect is any RelationalStatementIsolation
                  && open.dialect is any RelationalLinkedTruncating && RelationalStructureKind(open) != nil)

        await checkRedshiftDDLRuns(dialect: dialect, runner: runner)
        await checkRedshiftDDLPlans(dialect: dialect, session: session, runner: runner)
        checkRedshiftDDLStorage(dialect: dialect)
        await checkRedshiftDDLDrops(controller, open: open)
        await checkRedshiftDDLGrantsAcknowledgment(controller, open: open)
        checkRedshiftDDLMenus(controller)
    }

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "ddl" or isn't given (SelfTest+RedshiftLive.swift). Check names start
    /// "redshift live ddl". It works on a table of its own in public, `puggledb_ddl_<hex>`, with an identity column, a
    /// distribution key, a sort key, rows, a comment and a grant, through the structure tab as a person would: changes
    /// made in place, a VARCHAR made longer, the distribution set in Storage, a rebuild that keeps what the table had,
    /// Script As ▸ CREATE, and the explorer's drop.
    static func checkRedshiftLiveDDL(_ run: RedshiftLiveRun) async {
        let open = run.open, session = run.session, workspace = run.controller.workspace
        guard let dialect = open.dialect as? RedshiftDialect, let runner = RelationalConnectionChangeRunner(open) else {
            check("redshift live ddl: the window’s connection has Redshift’s dialect, and runs changes", false)
            return
        }
        let database = session.defaultDatabase
        let name = "puggledb_ddl_" + String(UInt32.random(in: 1...UInt32.max), radix: 16)
        let ref = RelationalObjectRef(database: database, schema: "public", name: name)
        let table = "public." + name
        func execute(_ sql: String) async -> String? {
            do {
                _ = try await session.execute(sql, in: database)
                return nil
            } catch {
                return OpenConnection.message(error)
            }
        }
        func rows(_ sql: String) async -> [[String?]] { (try? await session.query(sql, in: database).rows) ?? [] }
        func value(_ sql: String) async -> String? { await rows(sql).first?.first ?? nil }
        func columns() async -> [String] {
            await rows("""
                SELECT column_name || ' ' || data_type || COALESCE('(' || character_maximum_length || ')', '') FROM information_schema.columns
                WHERE table_schema = 'public' AND table_name = '\(name)' ORDER BY ordinal_position
                """).compactMap { $0.first ?? nil }
        }
        func columnNames() async -> [String] { await columns().map { $0.split(separator: " ").first.map(String.init) ?? "" } }
        func layout() async -> RedshiftTableLayout? {
            (try? await dialect.catalog.details(of: ref, session: session)).flatMap(RedshiftTablePlanner.layout(of:))
        }

        var problem: String?
        for statement in [
            """
            CREATE TABLE \(table) (id bigint IDENTITY(1, 1) NOT NULL, customer_id integer NOT NULL, note varchar(20), placed timestamp, PRIMARY KEY (id))
            DISTSTYLE KEY DISTKEY (customer_id) COMPOUND SORTKEY (placed)
            """,
            "INSERT INTO \(table) (customer_id, note, placed) VALUES (10, 'north', '2026-01-02 03:04:05'), (20, 'south', '2026-02-03 04:05:06')",
            "COMMENT ON TABLE \(table) IS 'Orders, one row each'",
            "GRANT SELECT ON \(table) TO puggle_limited",
        ] where problem == nil {
            problem = await execute(statement)
        }
        guard problem == nil else {
            check("redshift live ddl: a table with an identity column, a distribution key, a sort key, rows, a comment and a grant is made", false, problem ?? "")
            _ = await execute("DROP TABLE IF EXISTS \(table)")
            return
        }

        let structure = workspace.openStructure(ref, in: open)
        _ = await waitFor(30) { structure.details != nil || structure.loadError != nil }
        guard let details = structure.details, let kind = structure.structureKind else {
            check("redshift live ddl: a table’s structure opens", false, structure.loadError ?? "")
            workspace.closeTabs { $0.structure === structure }
            _ = await execute("DROP TABLE IF EXISTS \(table)")
            return
        }
        let opened = RedshiftTablePlanner.layout(of: details)
        check("redshift live ddl: a table’s structure reads its columns, identity, primary key, distribution and sort key from the stand-in, and can be changed",
              structure.canChange && details.columns.map(\.name) == ["id", "customer_id", "note", "placed"] && details.columns.first.map { $0.identity != RelationalColumnInfo.Identity.none } == true
                  && details.constraints.contains { $0.kind == .primaryKey && $0.columns == ["id"] }
                  && opened?.distribution == .key("customer_id") && opened?.sortKey == .compound(["placed"]),
              "\(details.columns.map(\.name)) \(String(describing: opened))")

        /// Plans edits on the table as it is now, runs them as the review does, and reads the table again.
        func change(_ edits: [RelationalTableEdit]) async -> (plan: RelationalChangePlan?, change: RelationalChange?, problem: String?,
                                                                after: RelationalTableDetails?) {
            var plan: RelationalChangePlan?
            var change: RelationalChange?
            do {
                let now = try await dialect.catalog.details(of: ref, session: session)
                plan = try await kind.plan(edits, for: now, session: session)
                change = plan.map { kind.change(for: $0, database: database) }
                if let change { try await runner.runChange(change) }
                return (plan, change, nil, try await dialect.catalog.details(of: ref, session: session))
            } catch {
                return (plan, change, OpenConnection.message(error), nil)
            }
        }
        func described(_ result: (plan: RelationalChangePlan?, change: RelationalChange?, problem: String?, after: RelationalTableDetails?)) -> String {
            (result.problem ?? "") + " / " + (result.plan?.statements ?? []).joined(separator: "; ") + " / " + (result.change?.note ?? "")
        }

        // In place: a column added with a default, one renamed and the table's comment, each its own statement, together.
        let inPlace = await change([
            .addColumn(RelationalColumnDraft(name: "status", type: "varchar(10)", isNullable: false, defaultExpression: "'open'")),
            .renameColumn(name: "note", to: "region"),
            .setComment(column: nil, text: "Orders, one row each, with their status"),
        ])
        let statuses = await rows("SELECT status FROM \(table) ORDER BY id").map { $0.first ?? nil }
        check("redshift live ddl: a column added with a default, one renamed and the table’s comment run in place, in one transaction, and the rows stay",
              inPlace.problem == nil && inPlace.plan?.requiresRebuild == false && inPlace.change?.mode == .together
                  && inPlace.after?.columns.map(\.name) == ["id", "customer_id", "region", "placed", "status"]
                  && inPlace.after?.object.comment == "Orders, one row each, with their status"
                  && statuses == ["open", "open"],
              described(inPlace) + " \(statuses)")

        // A VARCHAR made longer, with its column's comment: Redshift runs the ALTER only outside a transaction, so each
        // statement runs on its own, and the review says why.
        if let now = inPlace.after, let info = now.columns.first(where: { $0.name == "region" }) {
            var region = RelationalStructurePreview.draft(of: info, in: now)
            region.type = "varchar(40)"
            let longer = await change([.alterColumn(name: "region", draft: region), .setComment(column: "region", text: "Where it ships")])
            let widened = await columns()
            check("redshift live ddl: a VARCHAR made longer is one ALTER COLUMN … TYPE; with its comment, each statement runs on its own outside a transaction, saying why",
                  longer.problem == nil && longer.plan?.statements.contains("ALTER TABLE \(table) ALTER COLUMN region TYPE varchar(40)") == true
                      && longer.plan?.statements.count == 2 && longer.change?.mode == .eachOnItsOwn
                      && longer.plan?.notes.first?.hasPrefix("Redshift makes a VARCHAR longer only outside a transaction") == true
                      && widened.contains("region character varying(40)") && longer.after?.columns.first { $0.name == "region" }?.comment == "Where it ships",
                  described(longer) + " \(longer.plan?.notes ?? []) \(widened)")
        }

        // Storage: the distribution set to EVEN, in place.
        if let now = try? await dialect.catalog.details(of: ref, session: session), let settings = try? await kind.settings(of: now, session: session),
           let even = settings.settings.first(where: { $0.id == "distribution" })?.choices.first(where: { $0.id == "even" }) {
            var ran: String?
            do {
                try await runner.runChange(kind.change(even.statements, database: database))
            } catch {
                ran = OpenConnection.message(error)
            }
            let after = await layout()
            check("redshift live ddl: Storage sets the distribution to EVEN with ALTER DISTSTYLE, in place, and the catalog shows it",
                  ran == nil && even.statements == ["ALTER TABLE \(table) ALTER DISTSTYLE EVEN"] && after?.distribution == .even,
                  (ran ?? "") + " \(even.statements) \(String(describing: after?.distribution))")
        } else {
            check("redshift live ddl: Storage offers EVEN for the table’s distribution", false)
        }

        // A rebuild: `placed` moved second, which ALTER TABLE can't do. It keeps what the table had, and gives back the
        // grants SHOW GRANTS lists to the window's user: AWS shows someone who isn't a superuser only the grants to them
        // and to roles they own or hold, so puggle_limited's comes back only for a superuser, as the review says.
        func readable() async -> Bool {
            ["t", "true"].contains(await value("SELECT has_table_privilege('puggle_limited', '\(table)', 'select')")?.lowercased() ?? "")
        }
        let readableBefore = await readable()
        let listed = (try? await RedshiftGrantCatalog.grants(on: .table(ref), session: session))?
            .contains { $0.grantee == .user("puggle_limited") && $0.privilege == "SELECT" && $0.column == nil }
        let isSuperuser = ((try? await RedshiftHealthAccess.read(in: database, on: session)) ?? nil)?.isSuperuser
        let namesBefore = await columnNames()
        var wantedOrder = namesBefore.filter { $0 != "placed" }
        wantedOrder.insert("placed", at: min(1, wantedOrder.count))
        let select = "SELECT " + namesBefore.joined(separator: ", ") + " FROM \(table) ORDER BY id"
        let before = await rows(select)
        let highest = before.compactMap { $0.first.flatMap { $0 }.flatMap { Int64($0) } }.max() ?? 0
        let layoutBefore = await layout()
        let commentBefore = (try? await dialect.catalog.details(of: ref, session: session))?.object.comment
        let moved = await change([.moveColumn(name: "placed", to: 1)])
        let order = await columnNames()
        let after = await rows(select)
        check("redshift live ddl: moving a column rebuilds the table in one transaction, without TRUNCATE, keeping its rows",
              moved.problem == nil && moved.plan?.requiresRebuild == true && moved.change?.mode == .together
                  && moved.plan?.statements.contains { $0.uppercased().hasPrefix("TRUNCATE") } == false
                  && namesBefore.contains("placed") && order == wantedOrder && after == before && before.count == 2,
              described(moved) + " \(namesBefore) → \(order)")
        _ = await execute("INSERT INTO \(table) (placed, customer_id) VALUES ('2026-04-05 06:07:08', 30)")
        let next = await value("SELECT id FROM \(table) WHERE customer_id = 30").flatMap { Int64($0) } ?? 0
        let readableAfter = await readable()
        let owner = await value("SELECT tableowner FROM pg_catalog.pg_tables WHERE schemaname = 'public' AND tablename = '\(name)'")
        let left = await value("SELECT count(*) FROM pg_catalog.pg_tables WHERE schemaname = 'public' AND tablename LIKE '\(RedshiftTablePlanner.rebuildPrefix)%'")
        let layoutAfter = await layout()
        check("redshift live ddl: …and its identity numbers on past its values, and its comment, owner and layout stay, with no copy left",
              next > highest && commentBefore?.isEmpty == false && moved.after?.object.comment == commentBefore && owner == session.user
                  && layoutBefore != nil && layoutAfter?.distribution == layoutBefore?.distribution && layoutAfter?.sortKey == layoutBefore?.sortKey
                  && left == "0",
              "\(next) after \(highest), comment \(moved.after?.object.comment ?? "nil"), owner \(owner ?? "nil"), "
                  + "\(String(describing: layoutBefore)) → \(String(describing: layoutAfter)), left \(left ?? "nil")")
        check("redshift live ddl: …and puggle_limited’s SELECT comes back exactly when SHOW GRANTS lists it to the window’s user, as the review says, "
                + "asking someone who isn’t a superuser to accept that",
              readableBefore && listed != nil && readableAfter == listed && isSuperuser != nil
                  && moved.plan?.notes.contains { $0.contains("grants as SHOW GRANTS lists them to you, so one you can’t see isn’t") } == true
                  && moved.plan?.acknowledgment == (isSuperuser == true ? nil : RedshiftTablePlanner.grantsAcknowledgment),
              "listed \(listed.map(String.init) ?? "nil"), readable \(readableBefore) → \(readableAfter), superuser \(isSuperuser.map(String.init) ?? "nil"), "
                  + "\(moved.plan?.acknowledgment ?? "no acknowledgment"), \(moved.plan?.notes ?? [])")

        // Script As ▸ CREATE writes the table as it is now, in Redshift's words.
        do {
            let text = try await dialect.script(.create, for: .object(ref, .table), options: RelationalScriptOptions(), session: session)
            let distribution = layoutAfter.map { "DISTSTYLE " + $0.distribution.style } ?? "DISTSTYLE"
            check("redshift live ddl: Script As ▸ CREATE writes the table with its identity, distribution and sort key",
                  text.contains("CREATE TABLE") && text.contains("IDENTITY(") && text.contains(distribution) && text.contains("SORTKEY"), text)
        } catch {
            check("redshift live ddl: Script As ▸ CREATE writes the table", false, OpenConnection.message(error))
        }
        workspace.closeTabs { $0.structure === structure }

        // The explorer's drop, through its review.
        let node = RelationalExplorerNode(id: "databases/database:\(database)/schema:public/tables/table:\(name)", kind: "table", title: name, symbol: "tablecells",
                                          database: database, object: ref, target: .object(ref, .table))
        run.controller.presentDrop([node], on: open)
        if let review = RelationalChangeState.shown, review.title.contains(name) {
            _ = await waitFor(10) { review.warning?.hasPrefix("Reading") == false }
            review.typedName = review.confirmName ?? ""
            let dropped = await review.run()
            let gone = await value("SELECT count(*) FROM pg_catalog.pg_tables WHERE schemaname = 'public' AND tablename = '\(name)'")
            check("redshift live ddl: the explorer’s drop review drops the table", dropped && gone == "0", (review.problem ?? "") + " \(review.change.statements)")
            if !dropped { review.close() }
            _ = await waitFor { run.window.attachedSheet == nil }
        } else {
            check("redshift live ddl: dropping a table opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        _ = await execute("DROP TABLE IF EXISTS \(table)")
    }

    // MARK: How changes run

    /// Two tables' TRUNCATE review runs each on its own, saying why; a row change of two statements still runs in one
    /// transaction; a VARCHAR made longer runs outside one, which the made-up account, like Redshift, insists on.
    private static func checkRedshiftDDLRuns(dialect: RedshiftDialect, runner: RelationalConnectionChangeRunner) async {
        func run(_ change: RelationalChange) async -> (ran: Bool, problem: String, sent: [String]) {
            SampleRedshift.recorder.clear()
            let review = RelationalChangeState(title: "Self-test", message: "", actionTitle: "Run", connection: runner, change: change)
            let ran = await review.run()
            return (ran, review.problem ?? "", redshiftDDLSent(by: change))
        }
        func began(_ sent: [String]) -> Bool { sent.contains { $0.uppercased().hasPrefix("BEGIN") } }

        let events = RelationalObjectRef(database: "dev", schema: "public", name: "events")
        let orders = RelationalObjectRef(database: "dev", schema: "public", name: "orders")
        let truncate = RelationalChange(dialectStatements: dialect.truncate([events, orders], options: []), mode: .together, database: "dev", dialect: dialect)
        let truncated = await run(truncate)
        check("redshift ddl: two tables' TRUNCATE review runs each on its own, and says why in Redshift's words",
              truncate.mode == .eachOnItsOwn && !truncate.runsInTransaction
                  && truncate.note == "Redshift commits each TRUNCATE as it runs, so each statement runs on its own: if one fails, the ones before it stay emptied.",
              "\(truncate.mode) / " + truncate.note)
        check("redshift ddl: …and runs both, one after the other, with no transaction around them",
              truncated.ran && truncated.sent == ["TRUNCATE public.events;", "TRUNCATE public.orders;"], truncated.problem + " \(truncated.sent)")

        let rows = RelationalChange(dialectStatements: ["UPDATE public.orders SET status = 'shipped' WHERE id = 101",
                                                        "INSERT INTO public.events (kind) VALUES ('shipped')"],
                                    mode: .together, database: "dev", dialect: dialect)
        let changed = await run(rows)
        check("redshift ddl: a row change of two statements still runs them together, in one transaction",
              rows.mode == .together && rows.runNote == nil && changed.ran && began(changed.sent) && changed.sent.count == 4,
              "\(rows.mode) " + changed.problem + " \(changed.sent)")

        let widening = ["ALTER TABLE public.customers ALTER COLUMN name TYPE varchar(120)", "COMMENT ON COLUMN public.customers.name IS 'What they’re called'"]
        let alone = dialect.structureChange(widening, together: true, database: "dev")
        let widened = await run(alone)
        let refused = await run(RelationalChange(statements: widening, mode: .together, database: "dev"))
        check("redshift ddl: a VARCHAR made longer runs outside a transaction, each statement on its own, saying why",
              alone.mode == .eachOnItsOwn && alone.note.hasPrefix("Redshift makes a VARCHAR longer only outside a transaction")
                  && widened.ran && !began(widened.sent),
              alone.note + " " + widened.problem + " \(widened.sent)")
        check("redshift ddl: …which the made-up account insists on, as Redshift does",
              !refused.ran && refused.problem.contains("ALTER TABLE ALTER COLUMN cannot run inside a transaction block"), refused.problem)
    }

    /// What a change sent the made-up account since the recorder was cleared: its statements and its transaction's,
    /// without what the window read meanwhile.
    private static func redshiftDDLSent(by change: RelationalChange) -> [String] {
        SampleRedshift.recorder.sentSQL.filter { statement in
            change.statements.contains { statement.hasPrefix($0) } || ["BEGIN", "COMMIT", "ROLLBACK", "END"].contains { statement.uppercased().hasPrefix($0) }
        }
    }

    // MARK: Plans

    /// `public.orders` and `public.events` as the catalog gives their details: their columns and keys, and Redshift's
    /// facts in `properties`.
    private static func redshiftDDLDetails(_ name: String) -> RelationalTableDetails? {
        guard let table = SampleRedshiftData.tables.first(where: { $0.database == "dev" && $0.schema == "public" && $0.name == name }) else { return nil }
        let ref = table.ref
        let kind: RelationalObjectKind = table.kind == .materializedView ? .materializedView : table.isView ? .view : .table
        let columns = table.columns.enumerated().map { index, column in
            RelationalColumnInfo(name: column.name, position: index + 1, type: RelationalColumnType(name: column.type, category: column.category),
                                 isNullable: column.nullable, defaultExpression: column.defaultValue, identity: column.identity == nil ? .none : .always,
                                 identitySeed: column.identity == nil ? nil : "1", identityIncrement: column.identity == nil ? nil : "1",
                                 comment: column.comment)
        }
        let constraints = table.constraints.map { constraint in
            RelationalConstraint(name: constraint.name, kind: constraint.kind == .primaryKey ? .primaryKey : constraint.kind == .unique ? .unique : .foreignKey,
                                 columns: constraint.columns,
                                 foreignKey: constraint.references.map { target in
                                     let parts = target.split(separator: ".").map(String.init)
                                     return RelationalForeignKeyTarget(table: RelationalObjectRef(database: "dev", schema: parts[0], name: parts[1]),
                                                                       columns: constraint.referencedColumns)
                                 })
        }
        var properties: [String: String] = [:]
        if let distribution = table.distStyle { properties[RedshiftTableLayout.Property.distribution] = distribution }
        let sortColumns = table.columns.filter { $0.sortKey > 0 }.sorted { $0.sortKey < $1.sortKey }.map(\.name)
        if table.sortKeyStyle == "AUTO" {
            properties[RedshiftTableLayout.Property.sortKey] = "AUTO"
        } else if let style = table.sortKeyStyle, !sortColumns.isEmpty {
            properties[RedshiftTableLayout.Property.sortKey] = style + "(" + sortColumns.joined(separator: ", ") + ")"
        } else if kind == .table {
            properties[RedshiftTableLayout.Property.sortKey] = "NONE"
        }
        let encodings = table.columns.filter { !$0.encoding.isEmpty }.map { $0.name + " " + $0.encoding }
        if !encodings.isEmpty { properties[RedshiftTableLayout.Property.columnEncodings] = encodings.joined(separator: ", ") }
        if kind == .table {
            properties[RedshiftTableLayout.Property.encoding] = "By column"
            properties[RedshiftTableLayout.Property.backup] = table.backup ? "Yes" : "No"
        }
        if kind == .materializedView { properties[RedshiftTableProperties.autoRefresh] = "No" }
        return RelationalTableDetails(object: RelationalObject(ref: ref, kind: kind, owner: table.owner, comment: table.comment), columns: columns,
                                      constraints: constraints, properties: properties)
    }

    /// The structure tab's plans, read from the made-up account: a VARCHAR made longer in place; one with a default by a
    /// rebuild that sets the views over the table aside and makes them again; and a shorter one by a rebuild in one
    /// transaction that keeps the rows and the table's facts, run there.
    private static func checkRedshiftDDLPlans(dialect: RedshiftDialect, session: any RelationalSession, runner: RelationalConnectionChangeRunner) async {
        guard let customers = redshiftDDLDetails("customers"), let orders = redshiftDDLDetails("orders"), let events = redshiftDDLDetails("events") else {
            check("redshift ddl: the made-up account has public.customers, public.orders and public.events", false)
            return
        }
        func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) async -> (plan: RelationalChangePlan?, problem: String) {
            do {
                return (try await dialect.structurePlan(edits, for: table, session: session), "")
            } catch {
                return (nil, OpenConnection.message(error))
            }
        }
        func described(_ planned: (plan: RelationalChangePlan?, problem: String)) -> String {
            planned.plan.map { $0.statements.joined(separator: "; ") + " / " + $0.notes.joined(separator: " ") } ?? planned.problem
        }

        let longer = await plan([.alterColumn(name: "name", draft: RelationalColumnDraft(name: "name", type: "varchar(120)", isNullable: false))], for: customers)
        check("redshift ddl: a VARCHAR made longer is one ALTER COLUMN … TYPE, run outside a transaction",
              longer.plan?.statements == ["ALTER TABLE public.customers ALTER COLUMN name TYPE varchar(120)"] && longer.plan?.runsInTransaction == false
                  && longer.plan?.requiresRebuild == false, described(longer))

        // Redshift doesn't make a column with a default longer in place: orders' status is rebuilt, and the views over
        // orders (a view and a materialized view) are dropped first and made again after.
        let status = RelationalColumnDraft(name: "status", type: "varchar(40)", defaultExpression: "'open'::character varying")
        let defaulted = await plan([.alterColumn(name: "status", draft: status)], for: orders)
        let rebuilt = defaulted.plan?.statements ?? []
        check("redshift ddl: a VARCHAR with a default rebuilds the table, setting the views over it aside and making them again",
              defaulted.plan?.requiresRebuild == true && defaulted.plan?.runsInTransaction == true
                  && rebuilt.contains("DROP VIEW public.open_orders") && rebuilt.contains("DROP MATERIALIZED VIEW public.daily_totals")
                  && rebuilt.contains { $0.hasPrefix("CREATE VIEW public.open_orders AS") || $0.hasPrefix("CREATE OR REPLACE VIEW public.open_orders AS") }
                  && rebuilt.contains { $0.uppercased().hasPrefix("CREATE MATERIALIZED VIEW") && $0.contains("daily_totals") }
                  && rebuilt.contains("ALTER TABLE public.orders ADD CONSTRAINT orders_pkey PRIMARY KEY (id)"),
              described(defaulted))
        // puggle is a superuser, so SHOW GRANTS lists it every grant: orders' go back on the renamed copy, and the view's
        // on the view made again.
        let renamed = rebuilt.firstIndex(of: "ALTER TABLE public.\(RedshiftTablePlanner.rebuildPrefix)orders RENAME TO orders")
        let tableGrant = rebuilt.firstIndex(of: "GRANT SELECT ON TABLE public.orders TO GROUP readers")
        let viewMade = rebuilt.firstIndex { $0.hasPrefix("CREATE VIEW public.open_orders AS") || $0.hasPrefix("CREATE OR REPLACE VIEW public.open_orders AS") }
        let viewGrant = rebuilt.firstIndex(of: "GRANT SELECT ON TABLE public.open_orders TO ROLE reporting")
        var grantsFollow = false
        if let renamed, let tableGrant, let viewMade, let viewGrant { grantsFollow = tableGrant > renamed && viewGrant > viewMade }
        check("redshift ddl: …giving the table its grants back (SELECT to GROUP readers) and the view its own (SELECT to ROLE reporting)",
              grantsFollow && !(defaulted.plan?.notes ?? []).contains { $0.contains("couldn’t be read") }, described(defaulted))

        SampleRedshift.recorder.clear()
        let shortened = await plan([.alterColumn(name: "kind", draft: RelationalColumnDraft(name: "kind", type: "varchar(20)"))], for: events)
        let shorter = shortened.plan
        let statements = shorter?.statements ?? []
        let copy = "public." + RedshiftTablePlanner.rebuildPrefix + "events"
        check("redshift ddl: a shorter VARCHAR rebuilds the table in one transaction: a copy made with its layout, the rows copied, the table dropped and the copy renamed",
              shorter?.requiresRebuild == true && shorter?.runsInTransaction == true && statements.first?.hasPrefix("CREATE TABLE " + copy) == true
                  && statements.first?.contains("BACKUP NO") == true && statements.first?.contains("varchar(20)") == true
                  && statements.contains { $0.hasPrefix("INSERT INTO " + copy) && $0.hasSuffix("FROM public.events") }
                  && statements.contains("DROP TABLE public.events") && statements.contains("ALTER TABLE \(copy) RENAME TO events")
                  && statements.contains("COMMENT ON TABLE public.events IS 'Clicks, kept without a key'")
                  && !statements.contains { $0.uppercased().hasPrefix("TRUNCATE") },
              described(shortened))
        check("redshift ddl: …after asking the made-up account which views read the table",
              SampleRedshift.recorder.sentSQL.contains { $0.hasPrefix("SELECT DISTINCT view_ns.nspname AS view_schema") }, "\(SampleRedshift.recorder.sentSQL)")
        if let shorter {
            let change = dialect.structureChange(shorter.statements, together: shorter.runsInTransaction, database: "dev")
            SampleRedshift.recorder.clear()
            let review = RelationalChangeState(title: "Self-test", message: "", actionTitle: "Run", connection: runner, change: change)
            let ran = await review.run()
            let sent = redshiftDDLSent(by: change)
            check("redshift ddl: …and the rebuild runs in the made-up account, its statements in one transaction",
                  change.mode == .together && ran && sent.first?.uppercased().hasPrefix("BEGIN") == true && sent.last?.uppercased().hasPrefix("COMMIT") == true,
                  (review.problem ?? "") + " \(sent)")
        }
    }

    // MARK: Storage

    /// A table's Storage section: its distribution, sort key and encodings as settings Redshift changes in place, the
    /// rest as facts; a materialized view's auto refresh.
    private static func checkRedshiftDDLStorage(dialect: RedshiftDialect) {
        guard let orders = redshiftDDLDetails("orders"), let view = redshiftDDLDetails("daily_totals") else { return }
        let storage = RedshiftStructureStorage(table: orders, dialect: dialect).settings
        func setting(_ id: String) -> RelationalStructureSetting? { storage.settings.first { $0.id == id } }
        let distribution = setting("distribution")
        let sortKey = setting("sort-key")
        check("redshift ddl: a table's Storage shows its distribution and sort key as settings, each choice one ALTER Redshift runs in place",
              distribution?.current == "key:customer_id" && distribution?.choices.first { $0.id == "even" }?.statements == ["ALTER TABLE public.orders ALTER DISTSTYLE EVEN"]
                  && distribution?.choices.first { $0.id == "key:status" }?.statements == ["ALTER TABLE public.orders ALTER DISTSTYLE KEY DISTKEY status"]
                  && sortKey?.current == "compound:placed_at,id" && sortKey?.currentChoice?.title == "COMPOUND (placed_at, id)"
                  && sortKey?.choices.first { $0.id == "auto" }?.statements == ["ALTER TABLE public.orders ALTER SORTKEY AUTO"],
              "\(distribution?.current ?? "none") \(sortKey?.current ?? "none")")
        let status = setting("encoding:status")
        let encodeAuto = setting("encode-auto")
        check("redshift ddl: …each column's encoding, the choices its type takes, and ENCODE AUTO to turn back on",
              status?.current == "LZO" && status?.choices.first { $0.id == "ZSTD" }?.statements == ["ALTER TABLE public.orders ALTER COLUMN status ENCODE ZSTD"]
                  && status?.choices.contains { $0.id == "AZ64" } == false && encodeAuto?.current == "columns"
                  && encodeAuto?.choices.first { $0.id == "auto" }?.statements == ["ALTER TABLE public.orders ALTER ENCODE AUTO"],
              "\(status?.choices.map(\.id) ?? []) \(encodeAuto?.current ?? "none")")
        check("redshift ddl: …and the facts Redshift doesn't change in place, without the ones shown as settings",
              storage.storage.map(\.title) == ["Backup"] && storage.storage.first?.value == "Yes", storage.storage.map { "\($0.title): \($0.value)" }.joined(separator: ", "))

        let refresh = RedshiftStructureStorage(table: view, dialect: dialect).settings.settings.first { $0.id == "auto-refresh" }
        check("redshift ddl: a materialized view's Storage turns its auto refresh on and off",
              refresh?.current == "no" && refresh?.choices.first { $0.id == "yes" }?.statements == ["ALTER MATERIALIZED VIEW public.daily_totals AUTO REFRESH YES"],
              refresh?.choices.flatMap(\.statements).joined(separator: "; ") ?? "none")
    }

    // MARK: Drops

    /// The explorer's drop reviews: an external table dropped with a local table runs each DROP on its own, since
    /// Redshift drops an external table only outside a transaction; a schema's says what Redshift drops.
    private static func checkRedshiftDDLDrops(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        guard let window = controller.window else { return }
        func node(_ ref: RelationalObjectRef, _ kind: RelationalObjectKind) -> RelationalExplorerNode {
            let explorerKind = kind == .view ? "view" : "table"
            return RelationalExplorerNode(id: "databases/database:dev/schema:\(ref.schema)/\(explorerKind)s/\(explorerKind):\(ref.name)", kind: explorerKind,
                                          title: ref.name, symbol: "tablecells", database: ref.database, object: ref, target: .object(ref, kind))
        }
        let clicks = RelationalObjectRef(database: "dev", schema: "spectrum", name: "clicks")
        let events = RelationalObjectRef(database: "dev", schema: "public", name: "events")
        controller.presentDrop([node(clicks, .externalTable), node(events, .table)], on: open)
        if let review = RelationalChangeState.shown, review.title == "Drop 2 objects?" {
            _ = await waitFor(10) { review.warning?.hasPrefix("Reading") == false }
            let change = review.change
            check("redshift ddl: dropping an external table with a local table runs each DROP on its own, outside a transaction, and the review says so and why",
                  change.mode == .eachOnItsOwn && change.statements.count == 2 && change.statements.contains { $0.hasPrefix("DROP TABLE spectrum.clicks") }
                      && change.statements.contains { $0.hasPrefix("DROP TABLE public.events") }
                      && change.note == "Redshift drops an external table only outside a transaction, so each statement runs on its own: if one fails, "
                          + "the ones before it stay done.",
                  change.statements.joined(separator: "; ") + " / " + change.note + " / " + (review.warning ?? ""))
            review.close()
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("redshift ddl: dropping an external table with a local table opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        controller.presentDrop([node(clicks, .externalTable)], on: open)
        if let review = RelationalChangeState.shown, review.title.contains("“clicks”") {
            _ = await waitFor(10) { review.warning?.hasPrefix("Reading") == false }
            let change = review.change
            check("redshift ddl: dropping an external table alone runs outside a transaction, and the review says why",
                  change.mode == .eachOnItsOwn && change.statements.count == 1 && change.statements.first?.hasPrefix("DROP TABLE spectrum.clicks") == true
                      && change.note == "Redshift drops an external table only outside a transaction, so it runs on its own.",
                  change.statements.joined(separator: "; ") + " / " + change.note)
            review.close()
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("redshift ddl: dropping an external table alone opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        controller.presentDrop([node(events, .table)], on: open)
        if let review = RelationalChangeState.shown, review.title.contains("“events”") {
            _ = await waitFor(10) { review.warning?.hasPrefix("Reading") == false }
            check("redshift ddl: dropping a local table alone keeps the shared words for how it runs",
                  review.change.note == "It runs in dev.", review.change.note)
            check("redshift ddl: …and says the table and its rows go, without the indexes and triggers Redshift’s tables don’t have",
                  review.message == "The table and its rows are deleted from dev. This can’t be undone.", review.message)
            review.close()
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("redshift ddl: dropping a local table alone opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        controller.explorer.select([.node(open.id, node(events, .table))])
        controller.truncateTable(nil)
        if let review = RelationalChangeState.shown, review.title == "Delete every row in “events”?" {
            check("redshift ddl: Truncate… says the table’s columns and the rest stay, without the indexes Redshift’s tables don’t have",
                  review.message.hasSuffix(" is emptied at once; its columns and the rest stay. This can’t be undone."), review.message)
            review.close()
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("redshift ddl: Truncate… of a table opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        controller.explorer.select([])
        let redshift = RedshiftDialect(), snowflake = SnowflakeDialect(), sqlite = SQLiteDialect()
        check("redshift ddl: the Dump sheet says what comes with Redshift’s tables, foreign keys to tables left out among them, and offers neither "
                + "indexes and triggers to leave out nor a USE, which Redshift doesn’t have",
              !RelationalSheetWords.haveIndexesAndTriggers(redshift) && !RelationalSheetWords.dumpsStartWithUse(redshift)
                  && RelationalSheetWords.dumpedTablesNote(redshift).hasPrefix("Their keys, distribution style, sort keys and encodings come with them. "
                      + "So do foreign keys to tables left out")
                  && RelationalSheetWords.tableDropUndoSentence(redshift, tables: 2) == "This can’t be undone.",
              RelationalSheetWords.dumpedTablesNote(redshift))
        check("redshift ddl: …Snowflake’s sheets speak of no indexes or triggers either, and its drop review of UNDROP TABLE; a kind whose dialect "
                + "doesn’t say otherwise keeps the shared words",
              !RelationalSheetWords.haveIndexesAndTriggers(snowflake) && RelationalSheetWords.dumpedTablesNote(snowflake) == "Their keys come with them."
                  && RelationalSheetWords.dumpsStartWithUse(snowflake)
                  && RelationalSheetWords.tableDropUndoSentence(snowflake, tables: 1)
                      == "Snowflake can bring it back with UNDROP TABLE while Time Travel keeps it, unless it’s a hybrid table."
                  && RelationalSheetWords.tableDropUndoSentence(snowflake, tables: 3)
                      == "Snowflake can bring them back with UNDROP TABLE while Time Travel keeps them, except hybrid tables."
                  && RelationalSheetWords.haveIndexesAndTriggers(sqlite) && RelationalSheetWords.dumpsStartWithUse(sqlite)
                  && RelationalSheetWords.tableDropUndoSentence(sqlite, tables: 1) == "This can’t be undone."
                  && RelationalSheetWords.dumpedTablesNote(sqlite)
                      == "Their keys, indexes and triggers come with them; foreign keys to tables left out are left out too.")

        let schema = RelationalExplorerNode(id: "databases/database:dev/schema:sales", kind: "schema", title: "sales", symbol: "square.stack.3d.up",
                                            database: "dev", target: .schema(database: "dev", name: "sales"),
                                            values: ["schema": "sales", "schemaOrigin": "local"])
        controller.presentDrop([schema], on: open)
        if let review = RelationalChangeState.shown, review.title.contains("“sales”") {
            _ = await waitFor(10) { review.warning?.hasPrefix("Reading") == false }
            check("redshift ddl: a schema's drop review says, in Redshift's words, that only an empty schema is dropped unless what's in it goes too",
                  review.message == "Redshift drops only an empty schema, unless “Drop what depends on it too” is chosen: then everything in it goes with it. "
                      + "This can’t be undone." && review.options.contains { $0.id == "cascade" } && !review.message.contains("SQL Server"),
                  review.message + " / " + review.options.map(\.id).joined(separator: ", "))
            review.close()
            _ = await waitFor { window.attachedSheet == nil }
        } else {
            check("redshift ddl: a schema's drop opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }
    }

    // MARK: Grants a rebuild can't see

    /// A rebuild's review asks someone who isn't a superuser to tick a box accepting that the grants SHOW GRANTS doesn't
    /// list to them aren't given back, and keeps Run off until it's ticked; a superuser's review asks nothing more. puggle
    /// is the made-up account's superuser; analyst isn't one.
    private static func checkRedshiftDDLGrantsAcknowledgment(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        guard let window = controller.window, let session = open.session, var analyst = open.saved.redshift else { return }
        analyst.user = "analyst"
        let workspace = controller.workspace
        let structure = workspace.openStructure(RelationalObjectRef(database: "dev", schema: "public", name: "orders"), in: open)
        _ = await waitFor(30) { structure.details != nil || structure.loadError != nil }
        guard let details = structure.details, let kind = structure.structureKind else {
            check("redshift ddl: orders’ structure opens", false, structure.loadError ?? "")
            workspace.closeTabs { $0.structure === structure }
            return
        }
        // status has a default, so making it longer rebuilds the table.
        let status = RelationalColumnDraft(name: "status", type: "varchar(40)", defaultExpression: "'open'::character varying")
        let edits: [RelationalTableEdit] = [.alterColumn(name: "status", draft: status)]
        func review(as reader: any RelationalSession) async -> (state: RelationalChangeState?, problem: String) {
            do {
                let plan = try await kind.plan(edits, for: details, session: reader)
                return (structure.presentReview(of: plan, edits: edits, includesPending: false, kind: kind), "")
            } catch {
                return (nil, OpenConnection.message(error))
            }
        }
        func close(_ state: RelationalChangeState?) async {
            state?.close()
            _ = await waitFor { window.attachedSheet == nil }
        }

        let own = await review(as: session)
        if let state = own.state {
            state.typedName = state.confirmName ?? ""
            check("redshift ddl: a superuser’s rebuild review asks only for the table’s name before Run works",
                  state.acknowledgment == nil && state.canRun, "\(state.acknowledgment ?? "nil") \(state.canRun)")
        } else {
            check("redshift ddl: a superuser’s rebuild opens its review", false, own.problem)
        }
        await close(own.state)

        let others = await review(as: SampleRedshiftSession(profile: analyst))
        if let state = others.state {
            state.typedName = state.confirmName ?? ""
            let waits = !state.canRun
            state.isAcknowledged = true
            check("redshift ddl: the rebuild review of someone who isn’t a superuser keeps Run off until a box is ticked accepting that grants SHOW "
                    + "GRANTS doesn’t list to them aren’t given back",
                  state.acknowledgment == "Grants that SHOW GRANTS doesn’t list to you won’t be given back." && waits && state.canRun,
                  "\(state.acknowledgment ?? "nil") \(waits) \(state.canRun)")
        } else {
            check("redshift ddl: the rebuild of someone who isn’t a superuser opens its review", false, others.problem)
        }
        await close(others.state)
        workspace.closeTabs { $0.structure === structure }
    }

    // MARK: Menus

    /// Connection ▸ Schema Quota… is in the menu bar, and waits for a local schema to be selected.
    private static func checkRedshiftDDLMenus(_ controller: RedshiftWindowController) {
        let quota = #selector(RedshiftWindowController.setRedshiftSchemaQuota(_:))
        let inMenuBar = NSApp.mainMenu?.items.contains { $0.submenu?.items.contains { $0.action == quota } == true } == true
        let schema = RelationalExplorerNode(id: "databases/database:dev/schema:sales", kind: "schema", title: "sales", symbol: "square.stack.3d.up",
                                            database: "dev", target: .schema(database: "dev", name: "sales"),
                                            values: ["schema": "sales", "schemaOrigin": "local"])
        var external = schema
        external.values["schemaOrigin"] = "external"
        var system = schema
        system.target = .schema(database: "dev", name: "pg_catalog")
        check("redshift ddl: Connection ▸ Schema Quota… is in the menu bar, for a local schema only",
              inMenuBar && RedshiftWindowController.quotaSchema(of: schema)?.schema == "sales" && RedshiftWindowController.quotaSchema(of: external) == nil
                  && RedshiftWindowController.quotaSchema(of: system) == nil && (controller.explorerNode == nil ? controller.canPerformRedshiftDDLCommand(quota) == false : true))
        check("redshift ddl: a quota is read as Redshift takes it, and written in its biggest whole unit",
              RedshiftSchemaDDL.Quota("50 gb")?.sql == "50 GB" && RedshiftSchemaDDL.Quota("2048")?.sql == "2 GB" && RedshiftSchemaDDL.Quota("unlimited") == .unlimited
                  && RedshiftSchemaDDL.Quota("lots") == nil
                  && RedshiftSchemaDDL.quota(.megabytes(51_200), on: "sales") == "ALTER SCHEMA sales QUOTA 50 GB")
    }
}
#endif
