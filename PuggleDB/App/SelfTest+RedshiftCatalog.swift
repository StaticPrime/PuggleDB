#if DEBUG
import AppKit
import PuggleDBKit

/// The Catalog area's checks: the explorer's tree (databases, schemas, a schema's folders, tables, views, routines,
/// columns and keys, with Redshift's badges), Find in Explorer and revealing what it found, and what the Details pane
/// reads and shows (a table's layout, a column's place in it, a key Redshift doesn't check, a database, the cluster),
/// with a table read once for its columns and keys too.
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift catalog".
    static func checkRedshiftCatalog(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        if open.explorerRoots == nil { await open.loadExplorerRoots() }
        let roots = open.explorerRoots ?? []
        check("redshift catalog: the explorer shows Databases, then Datashares, then the cluster the window signed in to, named from its endpoint",
              roots.map(\.kind) == ["databases", "datashares", "cluster"] && roots.last?.detail == SampleRedshiftData.clusterIdentifier
                  && roots.last?.isExpandable == false,
              roots.map { "\($0.kind) \($0.detail ?? "")" }.joined(separator: ", "))

        let databases = await redshiftCatalogChildren(roots.first, in: open)
        let dev = databases.first { $0.title == "dev" }, share = databases.first { $0.title == "marketing_share" }
        check("redshift catalog: Databases lists the account's databases, the window's own marked Current and the one made from a datashare marked so",
              databases.map(\.title) == ["analytics", "dev", "marketing_share"] && dev?.badges.map(\.text) == ["Current"]
                  && share?.badges.map(\.text) == ["Datashare"] && share?.values["type"] == "shared",
              databases.map { "\($0.title) \($0.badges.map(\.text))" }.joined(separator: ", "))

        let schemas = await redshiftCatalogChildren(dev, in: open)
        let spectrum = schemas.first { $0.title == "spectrum" }
        check("redshift catalog: a database lists its schemas with Redshift's own last, and an external schema says the external database it maps",
              schemas.map(\.title) == ["public", "sales", "spectrum", "information_schema", "pg_catalog"] && spectrum?.badges.map(\.text) == ["External"]
                  && spectrum?.detail == "pugshop_lake" && spectrum?.values["type"] == "external" && schemas.last?.badges.map(\.text) == ["System"],
              schemas.map { "\($0.title) \($0.badges.map(\.text)) \($0.detail ?? "")" }.joined(separator: ", "))

        let folders = await redshiftCatalogChildren(schemas.first, in: open)
        let tables = await redshiftCatalogChildren(folders.first { $0.kind == "tables" }, in: open)
        let views = await redshiftCatalogChildren(folders.first { $0.kind == "views" }, in: open)
        let functions = await redshiftCatalogChildren(folders.first { $0.kind == "functions" }, in: open)
        let procedures = await redshiftCatalogChildren(folders.first { $0.kind == "procedures" }, in: open)
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "dev", schema: "public", name: name) }
        check("redshift catalog: a schema holds Tables, Views, Functions and Procedures, its tables in name order with their distribution style",
              folders.map(\.title) == ["Tables", "Views", "Functions", "Procedures"] && tables.map(\.title) == tables.map(\.title).sorted()
                  && ["customers", "events", "orders"].allSatisfy(tables.map(\.title).contains)
                  && tables.first?.detail?.hasPrefix("KEY") == true && tables.first?.target == .object(ref("customers"), .table),
              "\(folders.map(\.title)) \(tables.map { "\($0.title) \($0.detail ?? "")" })")
        check("redshift catalog: Views tells a materialized view, with its state from SVV_MV_INFO, and a late-binding view from a regular one",
              views.map(\.title) == ["daily_totals", "open_orders", "recent_events"] && views[0].badges.map(\.text) == ["Materialized"]
                  && views[0].values["stale"] == "false" && views[0].target == .object(ref("daily_totals"), .materializedView)
                  && views[1].badges.isEmpty && views[2].badges.map(\.text) == ["Late-Binding"],
              views.map { "\($0.title) \($0.badges.map(\.text)) \($0.values)" }.joined(separator: ", "))
        check("redshift catalog: Functions and Procedures list the schema's routines by name and argument types, a function with what it returns",
              functions.map(\.title) == ["with_tax(numeric)"] && functions.first?.detail == "numeric" && procedures.map(\.title) == ["close_old_orders(integer)"],
              "\(functions.map { "\($0.title) \($0.detail ?? "")" }) \(procedures.map(\.title))")
        await checkRedshiftCatalogProcedureParameters(open, procedure: procedures.first)

        let spectrumFolders = await redshiftCatalogChildren(spectrum, in: open)
        let external = await redshiftCatalogChildren(spectrumFolders.first, in: open)
        check("redshift catalog: an external schema holds only Tables, whose external tables are marked External",
              spectrumFolders.map(\.kind) == ["tables"] && external.map(\.title) == ["clicks", "page_views"]
                  && external.allSatisfy { $0.badges.map(\.text) == ["External"] }
                  && external.first?.target == .object(RelationalObjectRef(database: "dev", schema: "spectrum", name: "clicks"), .externalTable),
              external.map { "\($0.title) \($0.badges.map(\.text))" }.joined(separator: ", "))
        await checkRedshiftCatalogExternalTable(controller, open: open, folder: spectrumFolders.first)

        let customers = tables.first { $0.title == "customers" }, orders = tables.first { $0.title == "orders" }, events = tables.first { $0.title == "events" }
        let customerParts = await redshiftCatalogChildren(customers, in: open)
        let columns = await redshiftCatalogChildren(customerParts.first { $0.kind == "columns" }, in: open)
        let keys = await redshiftCatalogChildren(customerParts.first { $0.kind == "keys" }, in: open)
        let orderParts = await redshiftCatalogChildren(orders, in: open)
        let orderKeys = await redshiftCatalogChildren(orderParts.first { $0.kind == "keys" }, in: open)
        check("redshift catalog: a table's columns show their types and their places in its layout: the distribution key, the identity and the sort key",
              customerParts.map(\.title) == ["Columns", "Keys"] && columns.map(\.title) == ["id", "name", "email", "city", "created_at"]
                  && columns[0].detail == "integer, not null" && columns[0].badges.map(\.text) == ["Dist Key", "Identity"]
                  && columns[0].values["encoding"] == "az64" && columns[4].badges.map(\.text) == ["Sort Key 1"],
              columns.map { "\($0.title) \($0.detail ?? "") \($0.badges.map(\.text))" }.joined(separator: ", "))
        check("redshift catalog: a table's keys are its informational primary, unique and foreign keys",
              Set(keys.map(\.kind)) == ["primaryKey", "uniqueKey"] && Set(keys.map(\.title)) == ["customers_pkey", "customers_email_key"]
                  && orderKeys.contains { $0.kind == "foreignKey" && $0.title == "orders_customer_id_fkey" },
              "\(keys.map { "\($0.kind) \($0.title)" }) \(orderKeys.map { "\($0.kind) \($0.title)" })")

        await checkRedshiftCatalogSearch(controller, open: open)
        await checkRedshiftCatalogDetails(controller, open: open, customers: customers, events: events, columns: columns, keys: keys)

        let databaseRows = dev.flatMap { controller.redshiftCatalogProperties(for: .node(open.id, $0), connection: open) } ?? []
        let shareRows = share.flatMap { controller.redshiftCatalogProperties(for: .node(open.id, $0), connection: open) } ?? []
        check("redshift catalog: a database's details say what kind it is, its owner and isolation, and that the window signed in to it",
              databaseRows.contains { $0 == ("Kind", "Local") } && databaseRows.contains { $0 == ("Owner", "rdsdb") }
                  && databaseRows.contains { $0.0 == "Isolation" } && databaseRows.contains { $0.0 == "Connection" }
                  && shareRows.contains { $0.0 == "Kind" && $0.1.hasPrefix("Made from a datashare") } && !shareRows.contains { $0.0 == "Connection" },
              "\(databaseRows) \(shareRows)")
        let shareSchema = RelationalExplorerNode(id: "databases/database:sales_share/schema:public", kind: "schema", title: "public", symbol: "square.stack.3d.up",
                                                 database: "sales_share", target: .schema(database: "sales_share", name: "public"),
                                                 values: ["schema": "public", "origin": RedshiftObjectOrigin.datashare.rawValue])
        let kinds = (shareRows + RedshiftCatalogProperties.schema(shareSchema)).filter { $0.0 == "Kind" }.map(\.1)
        check("redshift catalog: a datashare's database and schema say they're changed only if the datashare allows writes, as Redshift's multi-warehouse writes do",
              kinds.count == 2 && kinds.allSatisfy { $0.hasSuffix("changed only if the datashare allows writes") && !$0.contains("can’t be changed") },
              "\(kinds)")
        let clusterRows = roots.last.flatMap { controller.redshiftCatalogProperties(for: .node(open.id, $0), connection: open) } ?? []
        check("redshift catalog: the cluster's details say how it's deployed, its identifier, endpoint and Region, from the connection alone",
              clusterRows.contains { $0 == ("Deployment", "Provisioned cluster") } && clusterRows.contains { $0 == ("Cluster", SampleRedshiftData.clusterIdentifier) }
                  && clusterRows.contains { $0 == ("Region", SampleRedshiftData.region) }
                  && clusterRows.contains { $0.0 == "Endpoint" && $0.1.hasPrefix(SampleRedshift.clusterHost + ":") },
              "\(clusterRows)")

        guard let session = open.session else { return }
        let reader = RedshiftCatalogReader()
        let lateBinding = (try? await reader.definition(of: .object(ref("recent_events"), .view), session: session)) ?? ""
        let materialized = (try? await reader.definition(of: .object(ref("daily_totals"), .view), session: session)) ?? ""
        let materializedDetails = try? await reader.details(of: ref("daily_totals"), session: session)
        check("redshift catalog: a late-binding view's CREATE ends WITH NO SCHEMA BINDING, and a materialized view's is its own, with its kind",
              lateBinding.lowercased().hasSuffix("with no schema binding;\n") && materialized.lowercased().hasPrefix("create materialized view")
                  && materializedDetails?.object.kind == .materializedView,
              "\(lateBinding) | \(materialized) | \(String(describing: materializedDetails?.object.kind))")
        controller.workspace.treeSelections = []
        controller.workspace.treeSelection = .connection(open.id)
        await checkRedshiftCatalogSignIn(controller)
        controller.workspace.treeSelections = []
        controller.workspace.treeSelection = .connection(open.id)
    }

    /// Signing in to a Serverless workgroup beside the window's connection: the explorer opens its Databases folder by
    /// itself, from what signing in listed (`RedshiftCatalogDatabaseHandoff`), so no statement is sent for it; opened
    /// again later, it sends SHOW DATABASES once.
    private static func checkRedshiftCatalogSignIn(_ controller: RedshiftWindowController) async {
        let saved = SampleRedshift.connection("Self-Test Redshift Catalog Serverless", deployment: .serverless)
        try? await controller.workspace.app.library.save(saved, secrets: ConnectionSecrets(password: "pw"))
        let start = SampleRedshift.recorder.sentSQL.count
        let open = controller.workspace.connect(saved)
        let folderID = "databases"
        func folderRead() -> Bool { open.explorerChildren[folderID] != nil || open.explorerErrors[folderID] != nil }
        // The explorer opens a new connection's Databases folder by itself; reading it here, if it hasn't yet, is the same read.
        let opened = await waitFor(5) { open.explorerRoots != nil && open.loadingNodes.isEmpty && folderRead() }
        if !opened, !open.loadingNodes.contains(folderID), let folder = open.explorerRoots?.first(where: { $0.id == folderID }) {
            await open.loadChildren(of: folder)
        }
        _ = await waitFor(5) { folderRead() && !open.loadingNodes.contains(folderID) }
        func databaseReads(since start: Int) -> [String] {
            SampleRedshift.recorder.sentSQL.dropFirst(start).filter {
                $0.contains("SHOW DATABASES") || $0.contains("svv_redshift_databases") || $0.contains("pg_database")
            }
        }
        let listed = open.explorerChildren[folderID] ?? []
        let firstReads = databaseReads(since: start)
        check("redshift catalog: signing in to a Serverless workgroup lists its databases once: the explorer's Databases folder opens from what "
                  + "signing in read, sending nothing, without an error",
              firstReads.isEmpty && open.explorerErrors[folderID] == nil && listed.map(\.title) == ["analytics", "dev", "marketing_share"]
                  && listed.first { $0.title == "dev" }?.badges.map(\.text) == ["Current"],
              open.explorerErrors[folderID].map { "The folder’s error: " + $0 } ?? (firstReads.joined(separator: " | ") + " \(listed.map(\.title))"))

        let again = SampleRedshift.recorder.sentSQL.count
        controller.explorer.forgetSubtree(of: folderID, in: open)
        if let folder = open.explorerRoots?.first(where: { $0.id == folderID }) {
            _ = await waitFor(5) { folderRead() && !open.loadingNodes.contains(folderID) }
            if !folderRead(), !open.loadingNodes.contains(folderID) { await open.loadChildren(of: folder) }
            _ = await waitFor(5) { folderRead() && !open.loadingNodes.contains(folderID) }
        }
        let laterReads = databaseReads(since: again)
        check("redshift catalog: …and opened again later, the folder reads the list afresh: SHOW DATABASES, once",
              laterReads == ["SHOW DATABASES"] && open.explorerErrors[folderID] == nil && open.explorerChildren[folderID]?.count == listed.count,
              open.explorerErrors[folderID].map { "The folder’s error: " + $0 } ?? laterReads.joined(separator: " | "))
        controller.workspace.disconnect(saved.id)
        await controller.workspace.app.library.delete([saved.id])
    }

    /// Execute Procedure…'s values by name: SHOW PROCEDURES lists only a procedure's argument types, so the console's
    /// support reads their names with SHOW PARAMETERS when it's asked, in one query, and the CALL passes the values in
    /// order. Arguments that name themselves need no read, and a procedure Redshift can't describe keeps its values
    /// named by their places, as before.
    private static func checkRedshiftCatalogProcedureParameters(_ open: RelationalOpenConnection, procedure: RelationalExplorerNode?) async {
        guard case .routine(let routine)? = procedure?.target, let session = open.session, let support = open.consoleSupport as? RedshiftDialect else {
            check("redshift catalog: Execute Procedure… names a procedure's values from SHOW PARAMETERS", false, String(describing: procedure?.target))
            return
        }
        func parameterReads(since start: Int) -> [String] {
            SampleRedshift.recorder.sentSQL.dropFirst(start).filter { $0.hasPrefix("SHOW PARAMETERS") || $0.contains("pg_proc_info") }
        }
        var start = SampleRedshift.recorder.sentSQL.count
        let parameters = (try? await support.procedureParameters(of: routine, session: session)) ?? []
        let reads = parameterReads(since: start)
        let call = support.executeScript(for: routine, parameters: parameters, arguments: ["days": .value("7")])
        check("redshift catalog: Execute Procedure… names a procedure's values from SHOW PARAMETERS, read once when it's asked, and its CALL passes them",
              routine.arguments == "integer" && parameters.map(\.name) == ["days"] && parameters.map(\.typeName) == ["integer"]
                  && parameters.allSatisfy { !$0.isOutput } && reads == ["SHOW PARAMETERS OF PROCEDURE dev.public.close_old_orders(integer)"]
                  && call == "CALL public.close_old_orders(7);",
              "\(routine.arguments) \(parameters.map { "\($0.name) \($0.typeName)" }) \(reads) \(call)")

        start = SampleRedshift.recorder.sentSQL.count
        var declared = routine, unknown = routine
        declared.arguments = "days integer"
        unknown.name = "close_older_orders"
        let named = (try? await support.procedureParameters(of: declared, session: session)) ?? []
        let placed = (try? await support.procedureParameters(of: unknown, session: session)) ?? []
        let otherReads = parameterReads(since: start)
        check("redshift catalog: …arguments that name themselves send nothing, and a procedure Redshift can't describe has its values named by their places",
              named.map(\.name) == ["days"] && placed.map(\.name) == ["$1"] && placed.map(\.typeName) == ["integer"]
                  && otherReads.first == "SHOW PARAMETERS OF PROCEDURE dev.public.close_older_orders(integer)" && otherReads.count == 2,
              "\(named.map(\.name)) \(placed.map(\.name)) \(otherReads)")
    }

    /// An external table made during the run shows under its external schema once the schema's Tables folder is read
    /// again, with its columns in Redshift's words, and Find in Explorer finds it; dropped, it goes. The catalog's answers
    /// list external tables as the run has them (the Sharing area's `sharingState`), not as the seed had them.
    private static func checkRedshiftCatalogExternalTable(_ controller: RedshiftWindowController, open: RelationalOpenConnection,
                                                         folder: RelationalExplorerNode?) async {
        guard let folder, let session = open.session else {
            check("redshift catalog: an external table made during the run shows under its external schema", false, "spectrum has no Tables folder")
            return
        }
        let name = "catalog_check_visits"
        let nodeID = folder.id + "/table:" + name
        func run(_ statement: String) async -> String? {
            do {
                _ = try await session.execute(statement, parameters: [], in: "dev", options: RelationalExecuteOptions())
                return nil
            } catch {
                return "\(error)"
            }
        }
        func readAgain() async -> [RelationalExplorerNode] { await redshiftCatalogReadAgain(folder, controller: controller, in: open) }

        if let failure = await run("CREATE EXTERNAL TABLE spectrum.\(name) (id integer, page varchar(200), seen_at timestamp)\nSTORED AS PARQUET\n"
                                   + "LOCATION 's3://pugshop-lake/\(name)/'") {
            check("redshift catalog: an external table made during the run shows under its external schema", false, "CREATE EXTERNAL TABLE: " + failure)
            return
        }
        let listed = await readAgain()
        let made = listed.first { $0.id == nodeID }
        let madeFolders = await redshiftCatalogChildren(made, in: open)
        let columns = await redshiftCatalogChildren(madeFolders.first, in: open)
        check("redshift catalog: an external table made during the run shows under its external schema, marked External, with its columns in Redshift's words",
              listed.map(\.title) == [name, "clicks", "page_views"] && made?.badges.map(\.text) == ["External"]
                  && made?.target == .object(RelationalObjectRef(database: "dev", schema: "spectrum", name: name), .externalTable)
                  && columns.map(\.title) == ["id", "page", "seen_at"]
                  && columns.map(\.detail) == ["integer", "character varying(200)", "timestamp without time zone"],
              open.explorerErrors[folder.id].map { "The folder’s error: " + $0 }
                  ?? "\(listed.map(\.title)) \(columns.map { "\($0.title) \($0.detail ?? "")" })")

        controller.explorer.searchFor(name)
        let searched = await waitFor(10) {
            if case .found = controller.explorer.search.states[open.id] { true } else { false }
        }
        var found: [RelationalExplorerNode] = []
        if case .found(let nodes) = controller.explorer.search.states[open.id] { found = nodes }
        controller.explorer.clearSearch()
        check("redshift catalog: …and Find in Explorer finds it as the tree's own node",
              searched && found.map(\.id) == [nodeID], found.map(\.id).joined(separator: ", "))

        let dropped = await run("DROP TABLE spectrum.\(name)")
        let after = await readAgain()
        check("redshift catalog: …and dropped, it's gone from its schema when the folder is read again",
              dropped == nil && after.map(\.title) == ["clicks", "page_views"], dropped ?? after.map(\.title).joined(separator: ", "))
    }

    /// Find in Explorer: tables and views by name, revealed in the tree.
    private static func checkRedshiftCatalogSearch(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        controller.explorer.searchFor("order")
        let searched = await waitFor(10) {
            if case .found = controller.explorer.search.states[open.id] { true } else { false }
        }
        var found: [RelationalExplorerNode] = []
        if case .found(let nodes) = controller.explorer.search.states[open.id] { found = nodes }
        let orders = found.first { $0.title == "orders" }
        check("redshift catalog: Find in Explorer finds tables and views by name across the databases, as the tree's own nodes",
              searched && orders?.id == "databases/database:dev/schema:public/tables/table:orders" && orders?.kind == "table"
                  && found.contains { $0.title == "open_orders" && $0.kind == "view" },
              found.map { "\($0.kind) \($0.id)" }.joined(separator: ", "))
        controller.explorer.clearSearch()
        var revealed = false
        if let orders { revealed = await controller.explorer.reveal(orders, in: open) }
        check("redshift catalog: …and what it found is revealed in the tree, its database, schema and folder opened",
              revealed && controller.workspace.treeSelection?.node?.id == orders?.id, controller.workspace.treeSelection?.node?.id ?? "nothing selected")
    }

    /// The Details pane: a table's layout facts, read once for its columns and keys too, a column's and a key's rows,
    /// the statement that makes the table, and Count Rows.
    private static func checkRedshiftCatalogDetails(_ controller: RedshiftWindowController, open: RelationalOpenConnection, customers: RelationalExplorerNode?,
                                                    events: RelationalExplorerNode?, columns: [RelationalExplorerNode], keys: [RelationalExplorerNode]) async {
        guard let customers, let events, let id = columns.first, let primaryKey = keys.first(where: { $0.kind == "primaryKey" }) else { return }
        let pane = controller.workspace.areaState("explorer.details") { RelationalDetailsModel() }
        func show(_ node: RelationalExplorerNode, force: Bool = true) async {
            let selection = RelationalTreeSelection.node(open.id, node)
            controller.explorer.select([selection])
            await pane.load(selection, connection: open, kind: controller, force: force)
        }

        await show(customers)
        let table = pane.details?.properties ?? [:]
        check("redshift catalog: a table's details say its distribution style, sort key, encodings and backup as a rebuild reads them, with its rows",
              table["Distribution Style"] == "KEY(id)" && table["Sort Key"] == "COMPOUND(created_at)" && table["Encoding"] == "By column"
                  && table["Backup"] == "Yes" && pane.details?.object.estimatedRows == 3 && pane.details?.definition?.hasPrefix("CREATE TABLE") == true,
              pane.detailsError ?? "\(table) \(pane.details?.object.estimatedRows ?? -1)")
        check("redshift catalog: …and the pane shows the statement that makes it",
              controller.redshiftCatalogDetailsSections(for: .node(open.id, customers), connection: open) != nil)

        await show(events)
        let automatic = pane.details?.properties ?? [:]
        check("redshift catalog: a table whose layout Redshift picks says AUTO, and one left out of snapshots says Backup No",
              automatic["Distribution Style"] == "AUTO(EVEN)" && automatic["Sort Key"] == "AUTO" && automatic["Backup"] == "No",
              pane.detailsError ?? "\(automatic)")

        await waitForRedshiftQuiet(controller, "redshift catalog", "before a column’s details are shown")
        SampleRedshift.recorder.clear()
        let revision = controller.workspace.treeRevision
        await show(id, force: false)
        let sent = SampleRedshift.recorder.sentSQL
        let columnRows = controller.redshiftCatalogProperties(for: .node(open.id, id), connection: open) ?? []
        check("redshift catalog: a column's details come from what was read about its table, without reading it again, and say its encoding, distribution key and identity",
              sent.isEmpty && columnRows.contains { $0 == ("Encoding", "az64") } && columnRows.contains { $0 == ("Identity", "IDENTITY(1, 1)") }
                  && columnRows.contains { $0.0 == "Distribution key" } && columnRows.contains { $0 == ("Position", "1") },
              "\(sent) (tree changed: \(controller.workspace.treeRevision != revision)) \(columnRows)")
        let keyRows = controller.redshiftCatalogProperties(for: .node(open.id, primaryKey), connection: open) ?? []
        check("redshift catalog: a key's details say its columns, and that Redshift doesn't check rows against it",
              keyRows.contains { $0 == ("Kind", "Primary key") } && keyRows.contains { $0 == ("Columns", "id") }
                  && keyRows.contains { $0.0 == "Checked" && $0.1.hasPrefix("No") },
              "\(keyRows)")

        await pane.countRows(of: RelationalObjectRef(database: "dev", schema: "public", name: "customers"), connection: open)
        check("redshift catalog: Count Rows counts a table's rows exactly", pane.exactCount == 3, pane.countError ?? "\(String(describing: pane.exactCount))")
    }

    /// A node's children as the sidebar reads them.
    private static func redshiftCatalogChildren(_ node: RelationalExplorerNode?, in open: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        guard let node else { return [] }
        if open.explorerChildren[node.id] == nil { await open.loadChildren(of: node) }
        return open.explorerChildren[node.id] ?? []
    }

    /// A folder's children read again, as Refresh reads them, within `seconds`: the sidebar reads a folder it shows open
    /// by itself, and one it doesn't is read here.
    private static func redshiftCatalogReadAgain(_ folder: RelationalExplorerNode, controller: RedshiftWindowController, in open: RelationalOpenConnection,
                                                 seconds: Double = 5) async -> [RelationalExplorerNode] {
        controller.explorer.forgetSubtree(of: folder.id, in: open)
        func settled() -> Bool {
            (open.explorerChildren[folder.id] != nil || open.explorerErrors[folder.id] != nil) && !open.loadingNodes.contains(folder.id)
        }
        _ = await waitFor(1) { settled() || open.loadingNodes.contains(folder.id) }
        if !settled(), !open.loadingNodes.contains(folder.id) { Task { await open.loadChildren(of: folder) } }
        _ = await waitFor(seconds) { settled() }
        return open.explorerChildren[folder.id] ?? []
    }

    /// What `work` gives within `seconds`, or nil when it hasn't finished by then: it's cancelled, and the check goes on
    /// without it, so a live check never waits on the stand-in without a limit.
    private static func redshiftCatalogWithin<Value>(_ seconds: Double, _ work: @escaping @MainActor () async -> Value) async -> Value? {
        let outcome = RedshiftCatalogLiveOutcome<Value>()
        let task = Task { outcome.value = await work() }
        if await waitFor(seconds, { outcome.value != nil }) { return outcome.value }
        task.cancel()
        return nil
    }

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "catalog" or isn't given (SelfTest+RedshiftLive.swift): Execute Procedure…'s
    /// values named from SHOW PARAMETERS, on a procedure the check makes, then the explorer from the roots to a table's
    /// columns and keys, the Details pane's layout facts, Find in Explorer and Count Rows, on a table and a view the
    /// check makes in `public` (where every Redshift user may make tables, though not schemas) and drops. Check names
    /// start "redshift live catalog".
    static func checkRedshiftLiveCatalog(_ run: RedshiftLiveRun) async {
        await checkRedshiftLiveCatalogProcedure(run)
        let open = run.open, session = run.session, controller = run.controller
        let database = session.defaultDatabase
        let table = "cat_live_app_\(UInt32.random(in: 1...UInt32.max))", view = table + "_v"
        /// A statement on the window's session, given 30 seconds: why it failed, or nil.
        func execute(_ statement: String) async -> String? {
            await redshiftCatalogWithin(30) { () -> String? in
                do {
                    _ = try await session.execute(statement, parameters: [], in: database, options: RelationalExecuteOptions())
                    return nil
                } catch {
                    return "\(error)"
                }
            } ?? "No answer within 30 seconds."
        }
        func dropBoth() async {
            _ = await execute("DROP VIEW IF EXISTS public.\(view)")
            _ = await execute("DROP TABLE IF EXISTS public.\(table)")
        }
        func children(_ node: RelationalExplorerNode?) async -> [RelationalExplorerNode] {
            await redshiftCatalogWithin(20) { await redshiftCatalogChildren(node, in: open) } ?? []
        }
        for statement in [
            "CREATE TABLE public.\(table) (id integer IDENTITY(1, 1) NOT NULL, listid integer NOT NULL DISTKEY, dateid smallint NOT NULL, "
                + "note varchar(40) ENCODE lzo, PRIMARY KEY (id)) SORTKEY (dateid)",
            "INSERT INTO public.\(table) (listid, dateid, note) VALUES (1, 1, 'a'), (2, 2, 'b')",
            "CREATE VIEW public.\(view) AS SELECT id, note FROM public.\(table)",
        ] {
            if let failure = await execute(statement) {
                check("redshift live catalog: the check makes a table and a view of its own in public on the stand-in", false, failure)
                await dropBoth()
                return
            }
        }

        if open.explorerRoots == nil { _ = await redshiftCatalogWithin(20) { await open.loadExplorerRoots() } }
        let roots = open.explorerRoots ?? []
        // The window may have read the tree before the table was made: read it again, as Refresh does.
        if let first = roots.first { controller.explorer.forgetSubtree(of: first.id, in: open) }
        let cluster = run.saved.redshift?.effectiveClusterIdentifier ?? ""
        check("redshift live catalog: the explorer shows Databases, Datashares and the cluster the window signed in to",
              roots.map(\.kind) == ["databases", "datashares", "cluster"] && roots.last?.detail == (cluster.isEmpty ? nil : cluster),
              open.explorerErrors[""] ?? roots.map { "\($0.kind) \($0.detail ?? "")" }.joined(separator: ", "))
        let databases = await children(roots.first)
        let current = databases.first { $0.title == database }
        let schemas = await children(current)
        let publicSchema = schemas.first { $0.title == "public" }
        check("redshift live catalog: Databases lists the window's database marked Current, whose schemas SHOW lists with public among them",
              current?.badges.map(\.text).contains("Current") == true && publicSchema != nil,
              "\(databases.map(\.title)) \(schemas.map(\.title)) \(open.explorerErrors.values.joined(separator: " | "))")
        let folders = await children(publicSchema)
        let tables = await children(folders.first { $0.kind == "tables" })
        let views = await children(folders.first { $0.kind == "views" })
        let made = tables.first { $0.title == table }
        let parts = await children(made)
        let columns = await children(parts.first { $0.kind == "columns" })
        let keys = await children(parts.first { $0.kind == "keys" })
        check("redshift live catalog: public lists the check's table and view, the table's columns with its distribution and sort keys, and its primary key",
              made != nil && views.contains { $0.title == view } && columns.map(\.title) == ["id", "listid", "dateid", "note"]
                  && columns[1].badges.map(\.text).contains("Dist Key") && columns[2].badges.map(\.text).contains("Sort Key 1")
                  && keys.contains { $0.kind == "primaryKey" },
              "\(tables.map(\.title)) \(views.map(\.title)) \(columns.map { "\($0.title) \($0.badges.map(\.text))" }) \(keys.map(\.kind)) "
                  + open.explorerErrors.values.joined(separator: " | "))

        if let made {
            let pane = controller.workspace.areaState("explorer.details") { RelationalDetailsModel() }
            let selection = RelationalTreeSelection.node(open.id, made)
            controller.explorer.select([selection])
            _ = await redshiftCatalogWithin(30) { await pane.load(selection, connection: open, kind: controller, force: true) }
            let properties = pane.details?.properties ?? [:]
            check("redshift live catalog: the table's details say its distribution style, sort key and backup, with SHOW TABLE's statement",
                  properties["Distribution Style"] == "KEY(listid)" && properties["Sort Key"] == "COMPOUND(dateid)" && properties["Backup"] == "Yes"
                      && pane.details?.definition?.uppercased().hasPrefix("CREATE TABLE") == true,
                  pane.detailsError ?? "\(properties)")
            _ = await redshiftCatalogWithin(30) {
                await pane.countRows(of: RelationalObjectRef(database: database, schema: "public", name: table), connection: open)
            }
            check("redshift live catalog: Count Rows counts the table's rows", pane.exactCount == 2, pane.countError ?? "\(String(describing: pane.exactCount))")
        }

        controller.explorer.searchFor(table)
        let searched = await waitFor(20) {
            if case .found = controller.explorer.search.states[open.id] { true } else { false }
        }
        var found: [RelationalExplorerNode] = []
        if case .found(let nodes) = controller.explorer.search.states[open.id] { found = nodes }
        check("redshift live catalog: Find in Explorer finds the check's table and view by name, as the tree's nodes",
              searched && found.map(\.id) == [made?.id, views.first { $0.title == view }?.id].compactMap { $0 }, found.map(\.id).joined(separator: ", "))
        controller.explorer.clearSearch()

        await dropBoth()
        if let current { controller.explorer.forgetSubtree(of: current.id, in: open) }
        controller.workspace.treeSelections = []
        controller.workspace.treeSelection = .connection(open.id)
    }

    /// Execute Procedure… on the stand-in, as it's used: a procedure the check makes in `public`, found in the explorer's
    /// Procedures folder (SHOW PROCEDURES, which lists only its argument types), has its values named by SHOW PARAMETERS,
    /// and the CALL written with those names runs in a console of its own, a value with a quote and a backslash passed
    /// whole. Every step has a time limit, and however the check ends it closes its console and drops its procedure.
    private static func checkRedshiftLiveCatalogProcedure(_ run: RedshiftLiveRun) async {
        let open = run.open, controller = run.controller, database = run.session.defaultDatabase
        guard let session = open.session, let support = open.consoleSupport as? RedshiftDialect else {
            check("redshift live catalog: Execute Procedure… names a procedure's values from SHOW PARAMETERS", false, "The window has no session.")
            return
        }
        let procedure = "puggledb_p_catalog_" + UUID().uuidString.prefix(8).lowercased()
        /// A statement on the window's session, given 30 seconds: its last result, or why it failed.
        func execute(_ statement: String) async -> (result: RelationalResult?, failure: String?) {
            await redshiftCatalogWithin(30) { () -> (result: RelationalResult?, failure: String?) in
                do {
                    return (try await session.execute(statement, parameters: [], in: database, options: RelationalExecuteOptions()).last, nil)
                } catch {
                    return (nil, "\(error)")
                }
            } ?? (nil, "No answer within 30 seconds.")
        }
        func children(_ node: RelationalExplorerNode?) async -> [RelationalExplorerNode] {
            await redshiftCatalogWithin(20) { await redshiftCatalogChildren(node, in: open) } ?? []
        }
        let drop = "DROP PROCEDURE public.\(procedure)(int, varchar)"
        let made = await execute("""
            CREATE OR REPLACE PROCEDURE public.\(procedure)(n int, note varchar)
            AS $$
            BEGIN
              RAISE INFO 'got % %', n, note;
            END;
            $$ LANGUAGE plpgsql
            """)
        if let failure = made.failure {
            check("redshift live catalog: the check makes a procedure of its own in public on the stand-in", false, failure)
            _ = await execute(drop)
            return
        }

        if open.explorerRoots == nil { _ = await redshiftCatalogWithin(20) { await open.loadExplorerRoots() } }
        let databases = await children(open.explorerRoots?.first)
        let schemas = await children(databases.first { $0.title == database })
        let folder = await children(schemas.first { $0.title == "public" }).first { $0.kind == "procedures" }
        // The folder may have been read before the procedure was made: read it again, as Refresh does.
        var procedures: [RelationalExplorerNode] = []
        if let folder { procedures = await redshiftCatalogReadAgain(folder, controller: controller, in: open, seconds: 20) }
        var routine: RelationalRoutine?
        if case .routine(let found)? = procedures.first(where: { $0.title.hasPrefix(procedure + "(") })?.target { routine = found }
        let shown = await execute("SHOW PARAMETERS OF PROCEDURE \(database).public.\(procedure)(integer, character varying)")
        let shownNames = shown.result.map { result in result.rows.map { result.value("parameter_name", in: $0) ?? "" } } ?? []
        var parameters: [RelationalProcedureParameter] = []
        if let routine {
            parameters = await redshiftCatalogWithin(30) { (try? await support.procedureParameters(of: routine, session: session)) ?? [] } ?? []
        }
        check("redshift live catalog: a procedure the check made is listed by its argument types alone, and Execute Procedure… names its values "
                  + "from SHOW PARAMETERS",
              routine?.arguments == "integer, character varying" && shownNames == ["n", "note"] && parameters.map(\.name) == ["n", "note"]
                  && parameters.first?.typeName == "integer" && parameters.allSatisfy { !$0.isOutput },
              "\(procedures.map(\.title)) \(routine?.arguments ?? "-") \(shownNames) \(shown.failure ?? "") "
                  + "\(parameters.map { "\($0.name) \($0.typeName)" }) " + open.explorerErrors.values.joined(separator: " | "))

        if let routine, parameters.count == 2 {
            let arguments: [String: RelationalProcedureArgument] = ["n": .value("7"), "note": .value(#"it's \ done"#)]
            let call = support.executeScript(for: routine, parameters: parameters, arguments: arguments)
            let console = RelationalConsoleModel.runProcedure(routine, parameters: parameters, arguments: arguments, connection: open,
                                                              workspace: controller.workspace)
            try? await Task.sleep(for: .milliseconds(30))
            let ended = await waitFor(30) { console.map { !$0.isBusy && $0.lastRun != nil } ?? true }
            let output = console?.messages.map(\.text) ?? []
            check("redshift live catalog: …and the CALL written with those names runs in a console of its own, a value with a quote and a backslash "
                      + "passed whole",
                  call == #"CALL public.\#(procedure)(7, 'it''s \\ done');"# && ended && console?.lastRun?.outcome == .succeeded
                      && output.contains { $0.contains(#"got 7 it's \ done"#) },
                  call + " | " + output.joined(separator: " | "))
            if let console { controller.workspace.closeTabs { $0.console === console } }
        }

        let dropped = await execute(drop)
        if let folder { controller.explorer.forgetSubtree(of: folder.id, in: open) }
        check("redshift live catalog: …and the check drops the procedure it made", dropped.failure == nil, dropped.failure ?? "")
    }
}

/// What a live check's step gave, kept for the check to read once the step ends (`SelfTest.redshiftCatalogWithin(_:_:)`).
private final class RedshiftCatalogLiveOutcome<Value> {
    var value: Value?
}
#endif
