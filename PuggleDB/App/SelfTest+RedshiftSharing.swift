#if DEBUG
import AppKit
import PuggleDBKit

/// The Sharing area's checks: external schemas and tables, and datashares. Offline, against the made-up account
/// (`SampleRedshift`, whose sharing answers are in SampleRedshift+Sharing.swift): what the Kit reads of datashares and
/// external schemas, with the warning a paused producer sends; the explorer's Datashares folder; the Datashares tab with
/// New Datashare…, Add to Datashare…, Grant Usage…, Revoke, Create Database…, Grant Usage on the database made and Drop,
/// and a change rolled back when one of its statements fails; the External Schemas tab with a partition's whole
/// location, New External Schema… (Redshift's notice shown), New External Table…, Add Partitions…, Set Location…, Set
/// Table Properties…, Set File Format… and the drops, each statement run on its own, outside a transaction, the ones
/// before a failure staying done; the explorer's items, and the menu bar. What the checks change is put back after them.
/// Check names start "redshift sharing".
extension SelfTest {
    /// The warning the made-up account sends with what `pricing_share` shares: its producer is paused.
    private static let redshiftPausedWarning = "the producer of datashare \"pricing_share\" is paused. Its objects are listed as they were when it paused."
    /// The folder of `spectrum.page_views`'s third partition: longer than the 128 characters SVV_EXTERNAL_PARTITIONS shows.
    private static let redshiftLongLocation =
        "s3://pugshop-lake/page_views/backfill/2026/03/03/from-the-click-collector-that-ran-before-the-lake-moved-to-parquet-files/day=2026-03-03/"
    /// The namespace `orders_share` is granted to.
    private static let redshiftConsumerNamespace = "0f9e8d7c-6b5a-4f3e-9d2c-1b0a9f8e7d6c"
    /// The producer of `pricing_share`.
    private static let redshiftPricingNamespace = "c3d4e5f6-a7b8-4c9d-8e0f-1a2b3c4d5e6f"

    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift sharing".
    static func checkRedshiftSharing(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        await waitForRedshiftQuiet(controller, "redshift sharing", "before the area starts")
        SampleRedshiftData.resetSharing()
        SampleRedshift.recorder.clear()
        defer { SampleRedshiftData.resetSharing() }
        controller.window?.makeFirstResponder(nil)
        guard let session = open.redshiftSession else {
            check("redshift sharing: the window's connection is signed in", false, "\(open.state)")
            return
        }
        await checkRedshiftSharingReads(session)
        let nodes = await checkRedshiftSharingExplorer(open)
        if let model = await checkRedshiftDatasharesTab(controller, open: open, pricing: nodes.pricing) {
            await checkRedshiftDatashareChanges(controller, model: model)
        }
        if let tool = await checkRedshiftExternalSchemasTab(controller, open: open) {
            await checkRedshiftExternalChanges(controller, tool: tool)
        }
        await checkRedshiftSharingItems(controller, open: open, folder: nodes.folder)
        checkRedshiftSharingMenus(controller, open: open)
        checkRedshiftSharingRunNotes()
        controller.workspace.closeTabs { $0.model is RedshiftDatasharesModel || $0.model is RedshiftExternalSchemasModel }
        controller.workspace.treeSelection = nil
        // A change to a database's external schemas or tables, or to the databases, has the explorer read every open row
        // under it again, a level at a time, down to an open table's columns: the area ends once that's read, so the next
        // area doesn't count it.
        await waitForRedshiftQuiet(controller, "redshift sharing", "after the area's last change")
    }

    /// What a review says of how an external change runs: on its own, outside a transaction; why only where Redshift
    /// requires it (an external table's DDL, CREATE DATABASE), which no AWS page does of an external schema's.
    private static func checkRedshiftSharingRunNotes() {
        let dialect = RedshiftDialect()
        let schema = RedshiftExternalSchemaInfo(name: "spectrum", kindNumber: 1, databaseName: "spectrumdb")
        let schemaDrop = RedshiftExternalSchemas.dropChange([schema])
        let tableDrop = RedshiftExternalTables.drop([RelationalObjectRef(database: "dev", schema: "spectrum", name: "clicks"),
                                                     RelationalObjectRef(database: "dev", schema: "spectrum", name: "views")])
        let schemaNote = RedshiftSharingReview.relationalChange(schemaDrop, database: "dev", dialect: dialect).note
        let tableNote = RedshiftSharingReview.relationalChange(tableDrop, database: "dev", dialect: dialect).note
        check("redshift sharing external: an external schema's review says it runs on its own, outside a transaction, without saying Redshift requires it; an external table's says why in its notes",
              schemaNote == "It runs on its own, outside a transaction." && !schemaDrop.notes.contains { $0.contains("inside a transaction") }
                  && tableNote == "Each statement runs on its own, outside a transaction: if one fails, the ones before it stay done."
                  && tableDrop.notes.contains("Each statement runs on its own: Redshift doesn’t change external tables inside a transaction."),
              schemaNote + " | " + tableNote + " | " + tableDrop.notes.joined(separator: " "))
    }

    // MARK: The made-up account's answers

    /// What the Kit reads of datashares and external schemas, as the tools and the explorer read them.
    private static func checkRedshiftSharingReads(_ session: any RedshiftSession) async {
        let dialect = RedshiftDatasharesModel.dialect(of: session)
        let catalog = RedshiftSharingCatalog(session: session, database: "dev", dialect: dialect)
        let namespace = (try? await catalog.namespace()) ?? ""
        let shares = (try? await catalog.datashares())?.value ?? []
        func share(_ name: String) -> RedshiftDatashareInfo? { shares.first { $0.name == name } }
        check("redshift sharing sample: SELECT current_namespace gives the namespace's GUID, and SVV_DATASHARES the datashare it shares from dev, then the two it's given, one with a database made from it",
              namespace == SampleRedshiftData.namespaceID && shares.map(\.name) == ["orders_share", "campaigns_share", "pricing_share"]
                  && share("orders_share")?.direction == .outbound && share("orders_share")?.sourceDatabase == "dev"
                  && share("campaigns_share")?.direction == .inbound && share("campaigns_share")?.consumerDatabase == "marketing_share"
                  && share("pricing_share")?.direction == .inbound && share("pricing_share")?.consumerDatabase == ""
                  && share("pricing_share")?.producerAccount == "345678901234" && share("pricing_share")?.producerNamespace == redshiftPricingNamespace,
              "\(namespace) " + shares.map { "\($0.name) \($0.direction.rawValue) \($0.sourceDatabase)/\($0.consumerDatabase)" }.joined(separator: ", "))

        if let pricing = share("pricing_share"), let orders = share("orders_share") {
            let objects = try? await catalog.objects(of: pricing)
            let described = try? await catalog.describe(pricing)
            check("redshift sharing sample: what a paused producer's datashare shares comes with Redshift's WARNING beside the rows, from SVV_DATASHARE_OBJECTS and from DESC DATASHARE … OF ACCOUNT … NAMESPACE",
                  objects?.value.map(\.name) == ["public", "public.prices"] && objects?.warnings == [redshiftPausedWarning]
                      && described?.value.map(\.name) == ["public", "public.prices"] && described?.warnings == [redshiftPausedWarning],
                  "\(objects?.value.map(\.name) ?? []) \(objects?.warnings ?? []) \(described?.value.map(\.name) ?? []) \(described?.warnings ?? [])")
            let consumers = (try? await catalog.consumers(of: orders.name))?.value ?? []
            let shown = (try? await catalog.shownDatashares(like: "orders%"))?.value ?? []
            check("redshift sharing sample: SVV_DATASHARE_CONSUMERS gives who a datashare is granted to, and SHOW DATASHARES LIKE matches names as LIKE does",
                  consumers.map(\.namespace) == [redshiftConsumerNamespace] && consumers.first?.account == SampleRedshiftData.accountID
                      && shown.map(\.name) == ["orders_share"] && shown.first?.direction == .outbound,
                  "\(consumers.map(\.namespace)) \(shown.map(\.name))")
        }

        let schemas = (try? await catalog.externalSchemas())?.value ?? []
        let databases = (try? await catalog.externalDatabases())?.value ?? []
        let tables = (try? await catalog.externalTables(inSchema: "spectrum"))?.value ?? []
        check("redshift sharing sample: SVV_EXTERNAL_SCHEMAS gives dev's AWS Glue Data Catalog schema with its IAM role, SVV_EXTERNAL_DATABASES its database, and SVV_EXTERNAL_TABLES its two tables",
              schemas.map(\.name) == ["spectrum"] && schemas.first?.source == .dataCatalog && schemas.first?.databaseName == "pugshop_lake"
                  && schemas.first?.options["IAM_ROLE"] == "arn:aws:iam::123456789012:role/pugshop-spectrum" && databases.map(\.name) == ["pugshop_lake"]
                  && tables.map(\.name) == ["clicks", "page_views"] && tables.last?.location == "s3://pugshop-lake/page_views/",
              "\(schemas.map(\.name)) \(schemas.first?.options ?? [:]) \(databases.map(\.name)) \(tables.map(\.name))")

        let pageViews = RelationalObjectRef(database: "dev", schema: "spectrum", name: "page_views")
        SampleRedshift.recorder.clear()
        let columns = (try? await catalog.externalColumns(of: pageViews))?.value ?? []
        let partitions = (try? await catalog.partitions(of: pageViews))?.value ?? []
        let sent = redshiftSharingSent
        check("redshift sharing sample: a partitioned table's partition column follows its columns, and a location SVV_EXTERNAL_PARTITIONS cuts at 128 characters is read whole from SHOW EXTERNAL TABLE … PARTITION",
              columns.map(\.name) == ["at", "page", "visitor", "day"] && RedshiftExternalTables.partitionKeys(of: columns) == ["day"]
                  && partitions.map(\.values) == [["2026-03-01"], ["2026-03-02"], ["2026-03-03"]] && partitions.last?.location == redshiftLongLocation
                  && sent.last == "SHOW EXTERNAL TABLE spectrum.page_views PARTITION",
              "\(columns.map(\.name)) \(partitions.map(\.location)) \(sent)")

        // External DDL in a transaction block is refused, as Redshift refuses it: why the tools run it on its own.
        if let connection = try? await session.openRedshiftConnection(to: "dev") {
            var refusal = ""
            _ = try? await connection.execute("BEGIN")
            do {
                _ = try await connection.execute("ALTER TABLE spectrum.page_views SET LOCATION 's3://pugshop-lake/elsewhere/'")
            } catch {
                refusal = OpenConnection.message(error)
            }
            _ = try? await connection.execute("ROLLBACK")
            await connection.close()
            check("redshift sharing sample: external DDL inside a transaction block is refused in Redshift's words, and changes nothing",
                  refusal.contains("cannot run inside a transaction block")
                      && SampleRedshiftData.sharingState.tables.first { $0.name == "page_views" }?.location == "s3://pugshop-lake/page_views/",
                  refusal)
        }
    }

    // MARK: The explorer

    /// The Datashares folder after the databases, its datashares, and what two of them share; the folder's and
    /// `pricing_share`'s nodes, for the checks after.
    private static func checkRedshiftSharingExplorer(_ open: RelationalOpenConnection) async -> (folder: RelationalExplorerNode?, pricing: RelationalExplorerNode?) {
        if open.explorerRoots == nil { await open.loadExplorerRoots() }
        let roots = open.explorerRoots ?? []
        guard let folder = roots.first(where: { $0.kind == RedshiftSharingExplorer.foldersKind }) else {
            check("redshift sharing explorer: the explorer has a Datashares folder", false, roots.map(\.title).joined(separator: ", "))
            return (nil, nil)
        }
        let shares = await sharingChildren(of: folder, in: open)
        let orders = shares.first { $0.title == "orders_share" }, pricing = shares.first { $0.title == "pricing_share" }
        check("redshift sharing explorer: the Datashares folder follows the databases, and lists the datashare shared from dev, then those given, with the database made from one",
              roots.firstIndex { $0.kind == RedshiftSharingExplorer.foldersKind } == 1 && folder.title == "Datashares"
                  && shares.map(\.title) == ["orders_share", "campaigns_share", "pricing_share"] && orders?.detail == "Outbound from dev"
                  && shares.first { $0.title == "campaigns_share" }?.detail == "Inbound, in marketing_share" && pricing?.detail == "Inbound, no database made from it",
              roots.map(\.title).joined(separator: ", ") + " / " + shares.map { "\($0.title): \($0.detail ?? "")" }.joined(separator: ", "))
        let shared = await sharingChildren(of: orders, in: open)
        let given = await sharingChildren(of: pricing, in: open)
        check("redshift sharing explorer: a datashare lists what it shares, schemas first, and a paused producer's warning is a row after what it lists",
              shared.map(\.title) == ["public", "public.customers", "public.orders"] && shared.map(\.detail) == ["Schema", "Table", "Table"]
                  && given.map(\.kind) == [RedshiftSharingExplorer.objectKind, RedshiftSharingExplorer.objectKind, RedshiftSharingExplorer.warningKind]
                  && given.last?.title == redshiftPausedWarning,
              shared.map(\.title).joined(separator: ", ") + " / " + given.map(\.title).joined(separator: ", "))
        return (folder, pricing)
    }

    private static func sharingChildren(of node: RelationalExplorerNode?, in open: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        guard let node else { return [] }
        if open.explorerChildren[node.id] == nil { await open.loadChildren(of: node) }
        return open.explorerChildren[node.id] ?? []
    }

    // MARK: The Datashares tab

    /// A double-click on `pricing_share` opens the Datashares tab with it selected: what it shares, and its producer's
    /// warning; then `orders_share`'s objects and consumer.
    private static func checkRedshiftDatasharesTab(_ controller: RedshiftWindowController, open: RelationalOpenConnection,
                                                   pricing: RelationalExplorerNode?) async -> RedshiftDatasharesModel? {
        await waitForRedshiftQuiet(controller, "redshift sharing", "before the Datashares tab opens")
        SampleRedshift.recorder.clear()
        guard let pricing, controller.openRedshiftSharingNode(pricing, connection: open),
              let model = controller.workspace.tab(RedshiftDatasharesModel.identity, in: open)?.model as? RedshiftDatasharesModel else {
            check("redshift sharing datashares: a double-click on a datashare opens the Datashares tab", false)
            return nil
        }
        model.start()
        let read = await waitFor(15) {
            model.reading.hasFinished && !model.reading.isReading && model.selected?.name == "pricing_share" && !model.isReadingDetails && !model.objects.isEmpty
        }
        let sent = redshiftSharingSent
        check("redshift sharing datashares: a double-click on a datashare opens the Datashares tab with it selected, what it shares, and its producer's warning above, read once each",
              read && model.namespace == SampleRedshiftData.namespaceID && model.shares.map(\.name) == ["orders_share", "campaigns_share", "pricing_share"]
                  && model.objects.map(\.name) == ["public", "public.prices"] && model.consumers.isEmpty && model.warnings == [redshiftPausedWarning]
                  && sent.filter { $0 == RedshiftDatashares.listSQL }.count == 1 && sent.filter { $0 == RedshiftDatashares.objectsSQL(share: "pricing_share") }.count == 1
                  && model.createDatabaseRefusal == nil && model.outboundRefusal != nil,
              "\(model.shares.map(\.name)) \(model.selected?.name ?? "none") \(model.objects.map(\.name)) \(model.warnings) \(sent)")

        guard let orders = model.shares.first(where: { $0.name == "orders_share" }) else { return model }
        model.selection = [orders.id]
        let detailed = await waitFor(10) { !model.isReadingDetails && model.consumers.count == 1 }
        check("redshift sharing datashares: a datashare this namespace shares shows what it shares and the namespace it's granted to, and can be changed",
              detailed && model.objects.map(\.name) == ["public", "public.customers", "public.orders"] && model.consumers.first?.namespace == redshiftConsumerNamespace
                  && model.outboundRefusal == nil && model.createDatabaseRefusal != nil,
              "\(model.objects.map(\.name)) \(model.consumers.map(\.namespace))")
        model.dismissWarnings()
        return model
    }

    /// The flow of the form sheet shown, once its form is of the type asked for.
    private static func sharingForm<Form: AnyObject>(_ type: Form.Type) async -> (RelationalFormFlow, Form)? {
        _ = await waitFor(10) { RelationalFormFlow.shown?.form is Form }
        guard let flow = RelationalFormFlow.shown, let form = flow.form as? Form else { return nil }
        return (flow, form)
    }

    /// A form's Review SQL…, then Run: the review, its statements and notes, and whether it ran.
    private static func reviewAndRun(_ flow: RelationalFormFlow) async -> (review: RelationalChangeState?, statements: [String], notes: [String], ran: Bool) {
        flow.showReview()
        guard let review = flow.review else { return (nil, [], [], false) }
        let statements = review.change.statements, notes = review.notes
        let ran = await review.run()
        return (review, statements, notes, ran)
    }

    /// Waits for the window's sheet to go.
    private static func sheetClosed(_ controller: RedshiftWindowController) async {
        _ = await waitFor(5) { controller.window?.attachedSheet == nil }
    }

    /// What the made-up account was sent since the recorder was cleared, each statement without the semicolon a change's
    /// review ends it with.
    private static var redshiftSharingSent: [String] {
        SampleRedshift.recorder.sentSQL.map { $0.hasSuffix(";") ? String($0.dropLast()) : $0 }
    }

    /// Whether `sent` has `statements` between BEGIN and COMMIT, in order, and no ROLLBACK.
    private static func ranTogether(_ statements: [String], in sent: [String]) -> Bool {
        sent.filter { $0 == "BEGIN" || $0 == "COMMIT" || $0 == "ROLLBACK" || statements.contains($0) } == ["BEGIN"] + statements + ["COMMIT"]
    }

    private static func checkRedshiftDatashareChanges(_ controller: RedshiftWindowController, model: RedshiftDatasharesModel) async {
        let ns = redshiftConsumerNamespace

        // New Datashare…: a schema with every table in it, granted to a namespace, in one transaction.
        SampleRedshift.recorder.clear()
        model.newDatashare()
        if let (flow, form) = await sharingForm(RedshiftDatashareCreateForm.self) {
            form.name = "Partners"
            form.schema = "Sales"
            form.grants = true
            form.consumerValue = ns
            let (review, statements, notes, ran) = await reviewAndRun(flow)
            let expected = ["CREATE DATASHARE partners", "ALTER DATASHARE partners ADD SCHEMA sales", "ALTER DATASHARE partners ADD ALL TABLES IN SCHEMA sales",
                            "GRANT USAGE ON DATASHARE partners TO NAMESPACE '\(ns)'"]
            let listed = await waitFor(10) { model.shares.contains { $0.name == "partners" } }
            let made = SampleRedshiftData.sharingState.datashares.first { $0.name == "partners" }
            check("redshift sharing datashares: New Datashare… makes a datashare of a schema and every table in it, granted to a namespace, in one transaction, its review saying what each statement shares and with whom",
                  ran && listed && statements == expected && ranTogether(expected, in: redshiftSharingSent)
                      && notes.first == "Makes datashare partners, sharing from database dev." && notes.contains("Shares schema sales with its consumers: namespace \(ns).")
                      && notes.contains { $0.hasPrefix("Lets namespace \(ns) make a database from partners") }
                      && made?.objects.map(\.name) == ["sales", "sales.regions"] && made?.consumers.map(\.namespace) == [ns] && model.notice == "The datashare was made.",
                  "\(statements) \(notes) \(review?.problem ?? "") \(redshiftSharingSent)")
            await sheetClosed(controller)
        } else {
            check("redshift sharing datashares: New Datashare… opens its sheet", false)
        }

        guard let partners = model.shares.first(where: { $0.name == "partners" }) else { return }
        model.selection = [partners.id]
        _ = await waitFor(10) { !model.isReadingDetails && model.objects.count == 2 && model.consumers.count == 1 }

        // Add to Datashare…: tables of a schema the datashare doesn't share yet share the schema first.
        SampleRedshift.recorder.clear()
        model.addObjects()
        if let (flow, form) = await sharingForm(RedshiftDatashareObjectsForm.self) {
            let suggested = form.schema
            form.schema = "public"
            form.names = "customers, Orders"
            let (review, statements, notes, ran) = await reviewAndRun(flow)
            let expected = ["ALTER DATASHARE partners ADD SCHEMA public", "ALTER DATASHARE partners ADD TABLE public.customers, public.orders"]
            let shown = await waitFor(10) { !model.isReadingDetails && model.objects.count == 5 }
            check("redshift sharing datashares: Add to Datashare… shares a schema before the tables in it, as Redshift needs, and the tab shows them",
                  ran && shown && suggested == "sales" && statements == expected && ranTogether(expected, in: redshiftSharingSent)
                      && notes.contains("Schema public is shared first: a datashare shares a schema before what’s in it.")
                      && model.objects.map(\.name) == ["public", "sales", "public.customers", "public.orders", "sales.regions"],
                  "\(statements) \(model.objects.map(\.name)) \(review?.problem ?? "")")
            await sheetClosed(controller)
        } else {
            check("redshift sharing datashares: Add to Datashare… opens its sheet", false)
        }

        // A statement that fails rolls back the ones before it: the datashare made first is gone.
        SampleRedshift.recorder.clear()
        model.newDatashare()
        if let (flow, form) = await sharingForm(RedshiftDatashareCreateForm.self) {
            form.name = "doomed"
            form.schema = "nowhere"
            let (review, statements, _, ran) = await reviewAndRun(flow)
            let sent = redshiftSharingSent
            check("redshift sharing datashares: when a datashare's later statement fails, its transaction is rolled back, so the datashare made first isn't there, and the review says why",
                  !ran && statements.count == 3 && review?.failure?.rolledBack == true && review?.problem?.contains("schema \"nowhere\" does not exist") == true
                      && sent.contains("ROLLBACK") && !sent.contains("COMMIT") && !SampleRedshiftData.sharingState.datashares.contains { $0.name == "doomed" },
                  "\(review?.problem ?? "it ran") \(sent)")
            review?.close()
            await sheetClosed(controller)
        } else {
            check("redshift sharing datashares: New Datashare… opens its sheet again", false)
        }

        // Grant Usage… to another AWS account through the data catalog, then Revoke.
        SampleRedshift.recorder.clear()
        model.grantUsage()
        if let (flow, form) = await sharingForm(RedshiftDatashareConsumerForm.self) {
            form.kind = .account
            form.value = "210987654321"
            form.viaDataCatalog = true
            let (_, statements, notes, ran) = await reviewAndRun(flow)
            let shown = await waitFor(10) { !model.isReadingDetails && model.consumers.count == 2 }
            check("redshift sharing datashares: Grant Usage… offers a datashare to another AWS account through the AWS Glue Data Catalog, saying an administrator authorizes it first",
                  ran && shown && statements == ["GRANT USAGE ON DATASHARE partners TO ACCOUNT '210987654321' VIA DATA CATALOG"]
                      && notes.first == "Offers partners to AWS account 210987654321 through the AWS Glue Data Catalog, and everything it shares."
                      && notes.contains { $0.contains("authorizes it in the AWS console") } && model.consumers.last?.account == "210987654321",
                  "\(statements) \(notes) \(model.consumers.map(\.account))")
            await sheetClosed(controller)
        } else {
            check("redshift sharing datashares: Grant Usage… opens its sheet", false)
        }
        if let account = model.consumers.first(where: { $0.account == "210987654321" }) {
            model.consumerSelection = [account.id]
            model.revokeUsage()
            if let review = RelationalChangeState.shown, review.title == "Revoke Datashare" {
                let statements = review.change.statements
                let ran = await review.run()
                let shown = await waitFor(10) { !model.isReadingDetails && model.consumers.count == 1 }
                check("redshift sharing datashares: Revoke takes a datashare back from the account it was offered to, saying what that account loses",
                      ran && shown && statements == ["REVOKE USAGE ON DATASHARE partners FROM ACCOUNT '210987654321'"] && review.isDestructive
                          && review.notes.first?.hasPrefix("AWS account 210987654321 loses partners at once") == true
                          && SampleRedshiftData.sharingState.datashares.first { $0.name == "partners" }?.consumers.map(\.namespace) == [ns],
                      "\(statements) \(review.notes) \(review.problem ?? "")")
                await sheetClosed(controller)
            } else {
                check("redshift sharing datashares: Revoke opens its review", false, RelationalChangeState.shown?.title ?? "none")
            }
        }

        // Create Database… from a datashare given to this namespace: on its own, outside a transaction.
        if let pricing = model.shares.first(where: { $0.name == "pricing_share" }) {
            model.selection = [pricing.id]
            SampleRedshift.recorder.clear()
            model.createDatabase()
            if let (flow, form) = await sharingForm(RedshiftDatashareDatabaseForm.self) {
                let suggested = form.name
                let (_, statements, notes, ran) = await reviewAndRun(flow)
                let shown = await waitFor(10) { model.shares.first { $0.name == "pricing_share" }?.consumerDatabase == "pricing" }
                let sent = redshiftSharingSent
                check("redshift sharing datashares: Create Database… makes a database from a datashare of another account on its own, outside a transaction, and the tab shows it made",
                      ran && shown && suggested == "pricing"
                          && statements == ["CREATE DATABASE pricing FROM DATASHARE pricing_share OF ACCOUNT '345678901234' NAMESPACE '\(redshiftPricingNamespace)'"]
                          && sent.contains(statements.first ?? "-") && !sent.contains("BEGIN") && notes.contains { $0.hasPrefix("Runs on its own") }
                          && model.notice == "Database pricing was made from pricing_share." && model.grantDatabaseRefusal == nil,
                      "\(statements) \(sent) \(model.notice ?? "")")
                await sheetClosed(controller)
            } else {
                check("redshift sharing datashares: Create Database… opens its sheet", false)
            }

            // Grant Usage on the database made, with Access's GRANT.
            SampleRedshift.recorder.clear()
            model.grantDatabaseUsage()
            if let (flow, form) = await sharingForm(RedshiftDatashareDatabaseGrantForm.self) {
                form.kind = .user
                form.name = "analyst"
                let (_, statements, _, ran) = await reviewAndRun(flow)
                let expected = RedshiftGrantSQL.grant(["USAGE"], on: .database("pricing", isShared: true), to: RedshiftGrantee(kind: .user, name: "analyst"))
                check("redshift sharing datashares: Grant Usage on a database made from a datashare grants USAGE on it with Access's GRANT",
                      ran && statements == [expected] && expected.hasPrefix("GRANT USAGE ON DATABASE pricing TO ") && redshiftSharingSent.contains(expected),
                      "\(statements) \(redshiftSharingSent)")
                await sheetClosed(controller)
            } else {
                check("redshift sharing datashares: Grant Usage on the database opens its sheet", false)
            }
        }

        // Drop: the name typed first, then every consumer loses it.
        if let partners = model.shares.first(where: { $0.name == "partners" }) {
            model.selection = [partners.id]
            SampleRedshift.recorder.clear()
            model.drop()
            if let review = RelationalChangeState.shown, review.title == "Drop Datashare" {
                let waits = !review.canRun
                review.typedName = "partners"
                let statements = review.change.statements
                let ran = await review.run()
                let gone = await waitFor(10) { !model.shares.contains { $0.name == "partners" } }
                check("redshift sharing datashares: Drop asks for the datashare's name, then drops it, saying every consumer loses it at once",
                      waits && ran && gone && statements == ["DROP DATASHARE partners"] && review.isDestructive
                          && review.notes.first?.contains("every consumer loses it at once") == true
                          && !SampleRedshiftData.sharingState.datashares.contains { $0.name == "partners" },
                      "\(statements) \(review.problem ?? "")")
                await sheetClosed(controller)
            } else {
                check("redshift sharing datashares: Drop opens its review", false, RelationalChangeState.shown?.title ?? "none")
            }
        }
    }

    // MARK: The External Schemas tab

    /// dev's External Schemas tab, opened at `spectrum.page_views`: its schemas, tables, columns and partitions.
    private static func checkRedshiftExternalSchemasTab(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async -> RedshiftExternalSchemasModel? {
        SampleRedshift.recorder.clear()
        let tool = controller.openRedshiftExternalSchemas(in: "dev", on: open, selecting: "spectrum", table: "page_views")
        tool.start()
        let read = await waitFor(15) { tool.selectedTable?.name == "page_views" && !tool.isReadingDetails && tool.partitions.count == 3 }
        let sent = redshiftSharingSent
        check("redshift sharing external: the External Schemas tab lists a database's external schemas and their data catalog databases, opens at the table asked for, and shows its partitions with a long location read whole",
              read && tool.schemas.map(\.name) == ["spectrum"] && tool.externalDatabases.map(\.name) == ["pugshop_lake"] && tool.tables.map(\.name) == ["clicks", "page_views"]
                  && tool.partitionKeys == ["day"] && tool.partitions.last?.location == redshiftLongLocation
                  && sent.contains("SHOW EXTERNAL TABLE spectrum.page_views PARTITION") && !sent.contains("BEGIN") && tool.warnings.isEmpty,
              "\(tool.schemas.map(\.name)) \(tool.tables.map(\.name)) \(tool.partitions.map(\.location)) \(tool.detailsProblem ?? tool.reading.problem ?? "")")
        return read ? tool : nil
    }

    private static func checkRedshiftExternalChanges(_ controller: RedshiftWindowController, tool: RedshiftExternalSchemasModel) async {
        let events = RelationalObjectRef(database: "dev", schema: "lake", name: "events")

        // New External Schema…: on its own, with Redshift's notice that the data catalog's database is there already.
        SampleRedshift.recorder.clear()
        tool.newSchema()
        if let (flow, form) = await sharingForm(RedshiftExternalSchemaForm.self) {
            form.name = "Lake"
            form.sourceDatabase = "pugshop_lake"
            let (review, statements, notes, ran) = await reviewAndRun(flow)
            let shown = await waitFor(10) { tool.selectedSchema?.name == "lake" && tool.tables.count == 2 }
            let sent = redshiftSharingSent
            check("redshift sharing external: New External Schema… makes a data catalog schema on its own, outside a transaction, and Redshift's notice that the database is there already stays shown",
                  ran && shown && statements == ["CREATE EXTERNAL SCHEMA lake\n  FROM DATA CATALOG\n  DATABASE 'pugshop_lake'\n  IAM_ROLE default\n  CREATE EXTERNAL DATABASE IF NOT EXISTS"]
                      && sent.contains(statements.first ?? "-") && !sent.contains("BEGIN") && review?.change.mode == .eachOnItsOwn
                      && notes.contains { $0.contains("the AWS Glue Data Catalog") } && tool.schemas.map(\.name) == ["lake", "spectrum"]
                      && tool.warnings == ["external database \"pugshop_lake\" already exists"] && tool.notice == "External schema lake was made.",
                  "\(statements) \(tool.schemas.map(\.name)) \(tool.warnings) \(review?.problem ?? "")")
            await sheetClosed(controller)
        } else {
            check("redshift sharing external: New External Schema… opens its sheet", false)
        }

        // New External Table…: partitioned, in the schema selected.
        SampleRedshift.recorder.clear()
        tool.newTable()
        if let (flow, form) = await sharingForm(RedshiftExternalTableForm.self) {
            let offered = (form.schema, form.schemas)
            form.name = "Events"
            form.columns = [RedshiftExternalColumnDraft(name: "seen_at", type: "timestamp"), RedshiftExternalColumnDraft(name: "page_name", type: "varchar(200)")]
            form.partitionColumns = [RedshiftExternalColumnDraft(name: "sale_day", type: "date")]
            form.location = "s3://pugshop-lake/events/"
            let (review, statements, _, ran) = await reviewAndRun(flow)
            let shown = await waitFor(10) { tool.selectedTable?.name == "events" && !tool.isReadingDetails && tool.partitionKeys == ["sale_day"] }
            check("redshift sharing external: New External Table… makes a partitioned Parquet table in the schema selected, on its own, and the tab shows it selected with its partition column",
                  ran && shown && offered.0 == "lake" && offered.1 == ["lake", "spectrum"]
                      && statements == ["CREATE EXTERNAL TABLE lake.events (\n  seen_at timestamp,\n  page_name varchar(200)\n)\nPARTITIONED BY (sale_day date)\nSTORED AS PARQUET\nLOCATION 's3://pugshop-lake/events/'"]
                      && !redshiftSharingSent.contains("BEGIN") && tool.partitions.isEmpty
                      && SampleRedshiftData.sharingState.tables.contains { $0.name == "events" && $0.catalogDatabase == "pugshop_lake" },
                  "\(offered) \(statements) \(tool.selectedTable?.name ?? "none") \(review?.problem ?? "")")
            await sheetClosed(controller)
        } else {
            check("redshift sharing external: New External Table… opens its sheet", false)
        }

        // Add Partitions…: a folder named after each partition's values under the table's, unless another is typed.
        SampleRedshift.recorder.clear()
        tool.addPartitions()
        if let (flow, form) = await sharingForm(RedshiftExternalPartitionsForm.self) {
            form.rows[0].values = ["2026-03-01"]
            form.addRow()
            form.rows[1].values = ["2026-03-02"]
            form.rows[1].location = "s3://pugshop-lake/events/late/2026-03-02/"
            let (review, statements, _, ran) = await reviewAndRun(flow)
            let shown = await waitFor(10) { tool.selectedTable?.name == "events" && !tool.isReadingDetails && tool.partitions.count == 2 }
            check("redshift sharing external: Add Partitions… adds them in one statement, run on its own, each in the folder named after its values unless another is typed, and the table stays selected",
                  ran && shown && statements == ["ALTER TABLE lake.events ADD IF NOT EXISTS\n  PARTITION (sale_day='2026-03-01') LOCATION 's3://pugshop-lake/events/sale_day=2026-03-01/'\n  PARTITION (sale_day='2026-03-02') LOCATION 's3://pugshop-lake/events/late/2026-03-02/'"]
                      && !redshiftSharingSent.contains("BEGIN") && tool.partitions.map(\.values) == [["2026-03-01"], ["2026-03-02"]],
                  "\(statements) \(tool.partitions.map(\.values)) \(review?.problem ?? "")")
            await sheetClosed(controller)
        } else {
            check("redshift sharing external: Add Partitions… opens its sheet", false)
        }

        // Set Location…: the table reads its files from another folder.
        tool.setLocation()
        if let (flow, form) = await sharingForm(RedshiftExternalLocationForm.self) {
            let current = form.location
            form.location = "s3://pugshop-lake/events-v2/"
            let (_, statements, _, ran) = await reviewAndRun(flow)
            let shown = await waitFor(10) { tool.selectedTable?.location == "s3://pugshop-lake/events-v2/" }
            check("redshift sharing external: Set Location… starts at the table's location and moves it with ALTER TABLE … SET LOCATION",
                  ran && shown && current == "s3://pugshop-lake/events/" && statements == ["ALTER TABLE lake.events SET LOCATION 's3://pugshop-lake/events-v2/'"],
                  "\(current) \(statements)")
            await sheetClosed(controller)
        } else {
            check("redshift sharing external: Set Location… opens its sheet", false)
        }

        // Set Table Properties…: the table's properties now above the ones to set; only those added are sent.
        SampleRedshift.recorder.clear()
        let before = tool.selectedTable?.parameters ?? [:]
        tool.setProperties()
        if let (flow, form) = await sharingForm(RedshiftExternalPropertiesForm.self) {
            let empty = form.problem
            form.properties = [RedshiftExternalProperty(key: "numrows", value: "1200")]
            let misspelt = form.problem
            form.properties = [RedshiftExternalProperty(key: "numRows", value: "1200"), RedshiftExternalProperty(key: "skip.header.line.count", value: "1")]
            let (review, statements, notes, ran) = await reviewAndRun(flow)
            let shown = await waitFor(10) { tool.selectedTable?.parameters["numRows"] == "1200" && tool.selectedTable?.parameters["skip.header.line.count"] == "1" }
            check("redshift sharing external: Set Table Properties… shows the table's properties, sends only those added, spelled as Redshift reads them, on its own, and the tab reads them back",
                  ran && shown && form.current == before && empty == "Add a property to set." && misspelt == "Property names are case-sensitive: write ‘numRows’."
                      && statements == ["ALTER TABLE lake.events SET TABLE PROPERTIES ('numRows'='1200', 'skip.header.line.count'='1')"]
                      && review?.change.mode == .eachOnItsOwn && !redshiftSharingSent.contains("BEGIN") && notes.contains("Sets numRows, skip.header.line.count on lake.events.")
                      && tool.notice == "The table properties of events are set.",
                  "\(empty ?? "") | \(misspelt ?? "") | \(statements) \(tool.selectedTable?.parameters ?? [:]) \(review?.problem ?? "")")
            await sheetClosed(controller)
        } else {
            check("redshift sharing external: Set Table Properties… opens its sheet", false)
        }

        // Set File Format…: one of the formats Redshift sets, starting at the table's own.
        SampleRedshift.recorder.clear()
        tool.setFileFormat()
        if let (flow, form) = await sharingForm(RedshiftExternalFileFormatForm.self) {
            let started = (current: form.current, format: form.format, problem: form.problem)
            form.format = .textFile
            let (review, statements, notes, ran) = await reviewAndRun(flow)
            let shown = await waitFor(10) { tool.selectedTable?.fileFormat == .textFile }
            check("redshift sharing external: Set File Format… starts at the table's format, offers only those Redshift sets, and changes it with ALTER TABLE … SET FILE FORMAT on its own",
                  ran && shown && started.current == .parquet && started.format == .parquet && started.problem == "It reads its files as Parquet already."
                      && statements == ["ALTER TABLE lake.events SET FILE FORMAT TEXTFILE"] && review?.change.mode == .eachOnItsOwn
                      && !redshiftSharingSent.contains("BEGIN") && notes.contains("lake.events reads its files as Text from now on. The files aren’t changed.")
                      && tool.notice == "The file format of events is set.",
                  "\(started) \(statements) \(tool.selectedTable?.inputFormat ?? "") \(review?.problem ?? "")")
            await sheetClosed(controller)
        } else {
            check("redshift sharing external: Set File Format… opens its sheet", false)
        }

        // Drop a partition.
        if let first = tool.partitions.first {
            tool.partitionSelection = [first.id]
            tool.dropPartitions()
            if let review = RelationalChangeState.shown, review.title == "Drop Partition" {
                let statements = review.change.statements
                let ran = await review.run()
                let shown = await waitFor(10) { !tool.isReadingDetails && tool.partitions.count == 1 }
                check("redshift sharing external: Drop Partition drops the partition selected from the catalog, its files left in Amazon S3",
                      ran && shown && statements == ["ALTER TABLE lake.events DROP PARTITION (sale_day='2026-03-01')"]
                          && review.notes.first?.contains("stay in Amazon S3") == true && tool.partitions.map(\.values) == [["2026-03-02"]],
                      "\(statements) \(review.problem ?? "")")
                await sheetClosed(controller)
            } else {
                check("redshift sharing external: Drop Partition opens its review", false, RelationalChangeState.shown?.title ?? "none")
            }
        }

        // Two tables dropped, the second missing: each runs on its own, so the first stays dropped, and the review says so.
        SampleRedshift.recorder.clear()
        var partly: [String]?
        RedshiftExternalForms.dropTables([events, RelationalObjectRef(database: "dev", schema: "lake", name: "nowhere")], on: tool.connection, over: controller.window,
                                         onPartlyApplied: { warnings in partly = warnings }) { _ in }
        if let review = RelationalChangeState.shown, review.title == "Drop External Tables" {
            let ran = await review.run()
            let sent = redshiftSharingSent
            check("redshift sharing external: dropping two external tables runs each on its own, so when the second fails the first stays dropped, and the review says so",
                  !ran && review.failure?.applied == ["DROP TABLE lake.events"] && review.problem?.contains("relation \"lake.nowhere\" does not exist") == true
                      && review.problem?.contains("stays applied") == true && partly != nil && !sent.contains("BEGIN")
                      && !SampleRedshiftData.sharingState.tables.contains { $0.name == "events" },
                  "\(review.problem ?? "it ran") \(sent)")
            review.close()
            await sheetClosed(controller)
        } else {
            check("redshift sharing external: dropping two external tables opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }

        // Drop External Schema: DROP EXTERNAL DATABASE is a choice, with CASCADE; left off, the data catalog's tables stay.
        _ = await waitFor(10) { !tool.reading.isReading && tool.schemas.contains { $0.name == "lake" } }
        tool.schemaSelection = ["lake"]
        tool.dropSchemas()
        if let review = RelationalChangeState.shown, review.title == "Drop External Schema" {
            let options = review.options.map(\.id)
            review.options[0].isOn = true
            let withDatabase = review.change.statements
            review.options[0].isOn = false
            let alone = review.change.statements
            review.typedName = "lake"
            let ran = await review.run()
            let shown = await waitFor(10) { !tool.reading.isReading && tool.schemas.map(\.name) == ["spectrum"] }
            let sharing = SampleRedshiftData.sharingState
            check("redshift sharing external: Drop External Schema offers to drop the data catalog's database too, always with CASCADE; without it the schema alone goes, and the other schema's tables stay",
                  ran && shown && options == ["database", "cascade"] && withDatabase == ["DROP SCHEMA lake DROP EXTERNAL DATABASE CASCADE"] && alone == ["DROP SCHEMA lake"]
                      && sharing.catalogDatabases.map(\.name) == ["pugshop_lake"] && sharing.tables.map(\.name) == ["clicks", "page_views"],
                  "\(options) \(withDatabase) \(alone) \(review.problem ?? "")")
            await sheetClosed(controller)
        } else {
            check("redshift sharing external: Drop External Schema opens its review", false, RelationalChangeState.shown?.title ?? "none")
        }
    }

    // MARK: The explorer's items

    /// What each row's menu offers, and one item run from it.
    private static func checkRedshiftSharingItems(_ controller: RedshiftWindowController, open: RelationalOpenConnection, folder: RelationalExplorerNode?) async {
        func titles(_ node: RelationalExplorerNode?) -> [String] {
            guard let node else { return [] }
            let menu = RelationalExplorerMenu(window: controller)
            controller.addRedshiftSharingItems(for: node, connection: open, to: menu)
            return menu.items.map(\.title)
        }
        let shares = await sharingChildren(of: folder, in: open)
        let orders = shares.first { $0.title == "orders_share" }
        let ordersObjects = await sharingChildren(of: orders, in: open)
        let campaigns = shares.first { $0.title == "campaigns_share" }
        let dev = RelationalExplorerNode(id: "databases/db:dev", kind: RelationalExplorerKinds.database, title: "dev", symbol: "cylinder", isExpandable: true,
                                         database: "dev", values: ["type": "local"])
        let shared = RelationalExplorerNode(id: "databases/db:marketing_share", kind: RelationalExplorerKinds.database, title: "marketing_share", symbol: "cylinder",
                                            isExpandable: true, database: "marketing_share", values: ["type": "shared"])
        let spectrum = RelationalExplorerNode(id: "databases/db:dev/schema:spectrum", kind: RelationalExplorerKinds.schema, title: "spectrum", symbol: "folder",
                                              isExpandable: true, database: "dev", target: .schema(database: "dev", name: "spectrum"),
                                              values: ["schema": "spectrum", "type": "external"])
        let pageViews = RelationalObjectRef(database: "dev", schema: "spectrum", name: "page_views")
        let table = RelationalExplorerNode(id: "databases/db:dev/schema:spectrum/table:page_views", kind: "table", title: "page_views", symbol: "tablecells",
                                           database: "dev", object: pageViews, target: .object(pageViews, .externalTable), values: ["schema": "spectrum"])
        let offered = [titles(folder), titles(orders), titles(campaigns), titles(ordersObjects.last), titles(dev), titles(shared), titles(spectrum), titles(table)]
        let expected = [
            ["Show Datashares", "New Datashare…"],
            ["Show in Datashares", "Add to Datashare…", "Grant Usage…", "Drop Datashare…"],
            ["Show in Datashares", "Grant Usage on Shared Database…"],
            ["Show in Datashares", "Remove from Datashare…"],
            ["External Schemas", "New External Schema…", "New Datashare…"],
            ["External Schemas", "New External Schema…", "Grant Usage on Shared Database…"],
            ["Show in External Schemas", "New External Table…", "Drop External Schema…"],
            ["Show Partitions", "Set Location…", "Set Table Properties…", "Set File Format…", "Add Partitions…"],
        ]
        check("redshift sharing explorer: each row's menu offers what can be done to it: the Datashares folder, a datashare shared or given, what one shares, a database or one made from a datashare, an external schema and an external table",
              offered == expected, offered.map { $0.joined(separator: ", ") }.joined(separator: " | "))

        // Show Partitions on the table's row brings the External Schemas tab forward at that table.
        let menu = RelationalExplorerMenu(window: controller)
        controller.addRedshiftSharingItems(for: table, connection: open, to: menu)
        if let item = menu.items.first(where: { $0.title == "Show Partitions" }) {
            controller.showRedshiftSharingItem(item)
            let tool = controller.workspace.tab(RedshiftExternalSchemasModel.identity(database: "dev"), in: open)?.model as? RedshiftExternalSchemasModel
            let shown = await waitFor(10) { tool?.selectedTable?.name == "page_views" && tool?.isReadingDetails == false && tool?.partitions.count == 3 }
            check("redshift sharing explorer: Show Partitions on an external table's row brings the External Schemas tab forward with the table selected",
                  shown && controller.workspace.selectedTab?.model === tool, tool?.selectedTable?.name ?? "no tab")
        }
    }

    // MARK: The menu bar

    private static func checkRedshiftSharingMenus(_ controller: RedshiftWindowController, open: RelationalOpenConnection) {
        typealias F = RedshiftWindowController
        MenuBuilder.follow(.redshift)
        func menuTitle(holding action: Selector) -> String? {
            NSApp.mainMenu?.items.first { $0.submenu?.items.contains { $0.action == action } == true }?.title
        }
        let connectionItems = [#selector(F.showRedshiftDatashares(_:)), #selector(F.showRedshiftExternalSchemas(_:)), #selector(F.newRedshiftDatashare(_:)),
                               #selector(F.newRedshiftExternalSchema(_:))]
        let tableItems = [#selector(F.setRedshiftExternalTableProperties(_:)), #selector(F.setRedshiftExternalTableFileFormat(_:))]
        let placed = connectionItems.map(menuTitle(holding:)) + ([#selector(F.newRedshiftExternalTable(_:))] + tableItems).map(menuTitle(holding:))
        check("redshift sharing menus: the Connection menu has Datashares, External Schemas, New Datashare… and New External Schema…, and the Tools menu New External Table…, Set Table Properties… and Set File Format…",
              placed == ["Connection", "Connection", "Connection", "Connection", "Tools", "Tools", "Tools"], "\(placed)")

        let spectrum = RelationalExplorerNode(id: "databases/db:dev/schema:spectrum", kind: RelationalExplorerKinds.schema, title: "spectrum", symbol: "folder",
                                              isExpandable: true, database: "dev", target: .schema(database: "dev", name: "spectrum"),
                                              values: ["schema": "spectrum", "type": "external"])
        controller.window?.makeFirstResponder(nil)
        controller.workspace.treeSelection = .node(open.id, spectrum)
        let onSchema = (connectionItems + [#selector(F.newRedshiftExternalTable(_:))]).map { controller.canPerformRedshiftSharingCommand($0) == true }
        let target = controller.redshiftSharingDatabase
        check("redshift sharing menus: with an external schema selected in the explorer, every command can run, in the schema's database",
              onSchema == Array(repeating: true, count: 5) && target?.database == "dev" && controller.redshiftExternalSchemaTarget?.schema == "spectrum"
                  && controller.canPerformRedshiftSharingCommand(#selector(NSResponder.selectAll(_:))) == nil,
              "\(onSchema) \(target?.database ?? "none")")

        // Set Table Properties… and Set File Format… act on the external table selected in the explorer, else on the
        // External Schemas tab's selected one: the tab in front has spectrum.page_views selected (Show Partitions, above).
        let tab = controller.workspace.selectedTab?.model as? RedshiftExternalSchemasModel
        let onSchemaTable = tableItems.map { controller.canPerformRedshiftSharingCommand($0) == true }
        let fromTab = controller.redshiftExternalTableTarget(sender: nil)
        let pageViews = RelationalObjectRef(database: "dev", schema: "spectrum", name: "page_views")
        let table = RelationalExplorerNode(id: "databases/db:dev/schema:spectrum/table:page_views", kind: "table", title: "page_views", symbol: "tablecells",
                                           database: "dev", object: pageViews, target: .object(pageViews, .externalTable), values: ["schema": "spectrum"])
        controller.workspace.treeSelection = .node(open.id, table)
        let onTable = tableItems.map { controller.canPerformRedshiftSharingCommand($0) == true }
        let fromExplorer = controller.redshiftExternalTableTarget(sender: nil)
        check("redshift sharing menus: Set Table Properties… and Set File Format… act on the external table selected in the explorer, else on the External Schemas tab's selected table",
              tab?.selectedTable?.name == "page_views" && onSchemaTable == [true, true] && fromTab?.tool === tab && fromTab?.table == pageViews
                  && onTable == [true, true] && fromExplorer?.tool == nil && fromExplorer?.table == pageViews,
              "\(tab?.selectedTable?.name ?? "no tab") \(onSchemaTable) \(onTable) \(fromTab.map { $0.table.displayName } ?? "none") \(fromExplorer.map { $0.table.displayName } ?? "none")")
        controller.workspace.treeSelection = nil
    }

    // MARK: Live

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "sharing" or isn't given (SelfTest+RedshiftLive.swift): what the Sharing area
    /// reads, the way the explorer and the tools read it; then Set Table Properties… and Set File Format… on an external
    /// table made for the check and dropped after it. Check names start "redshift live sharing".
    static func checkRedshiftLiveSharing(_ run: RedshiftLiveRun) async {
        let session = run.session
        let database = run.open.redshiftProfile?.effectiveDatabase ?? session.defaultDatabase
        let catalog = RedshiftSharingCatalog(session: session, database: database, dialect: RedshiftDatasharesModel.dialect(of: session))
        do {
            let namespace = try await catalog.namespace()
            check("redshift live sharing: SELECT current_namespace gives the namespace's GUID",
                  RedshiftDatashareConsumer.namespace(namespace).problem == nil, namespace)
        } catch {
            check("redshift live sharing: SELECT current_namespace answers", false, OpenConnection.message(error))
        }
        do {
            let shares = try await catalog.datashares()
            check("redshift live sharing: SVV_DATASHARES reads, each datashare with its direction, and each outbound one with the database it shares from",
                  shares.value.allSatisfy { $0.direction == .inbound || !$0.sourceDatabase.isEmpty }, shares.value.map(\.name).joined(separator: ", "))
        } catch {
            check("redshift live sharing: SVV_DATASHARES reads", false, OpenConnection.message(error))
        }
        do {
            let schemas = try await catalog.externalSchemas()
            let databases = try await catalog.externalDatabases()
            check("redshift live sharing: SVV_EXTERNAL_SCHEMAS and SVV_EXTERNAL_DATABASES read, each schema with its kind",
                  schemas.value.allSatisfy { $0.kindNumber > 0 }, schemas.value.map(\.name).joined(separator: ", ") + " / " + databases.value.map(\.name).joined(separator: ", "))
        } catch {
            check("redshift live sharing: SVV_EXTERNAL_SCHEMAS and SVV_EXTERNAL_DATABASES read", false, OpenConnection.message(error))
        }
        await checkRedshiftLiveExternalTableSettings(run)
    }

    /// Set Table Properties… and Set File Format… in the External Schemas tab, through their forms and reviews, on an
    /// external table made for the check: a Parquet table in an AWS Glue Data Catalog schema, which the stand-in keeps as
    /// records without reaching AWS. The window's user makes both, so it owns them as it would in Redshift; for that the
    /// stand-in's superuser gives it CREATE on the database when it hasn't it, and takes it back at the end, when the
    /// schema and its catalog database go.
    private static func checkRedshiftLiveExternalTableSettings(_ run: RedshiftLiveRun) async {
        let database = run.open.redshiftProfile?.effectiveDatabase ?? run.session.defaultDatabase
        let suffix = String(UInt32.random(in: 1...UInt32.max))
        let schema = "app_lake_\(suffix)", lake = "app_lake_db_\(suffix)"
        guard let user = run.saved.redshift?.user, let connector = run.app.relationalConnector(for: .redshift),
              let admin = DebugLaunchOptions.redshiftStandIn?.users.first(where: { $0.isSuperuser && !$0.password.isEmpty }) else {
            check("redshift live sharing: the stand-in names a superuser, to let the window's user make an external schema", false)
            return
        }
        let adminSession: any RelationalSession
        do {
            adminSession = try await connector.connect(redshiftConnection(run.saved, user: admin.name), secrets: ConnectionSecrets(password: admin.password))
        } catch {
            check("redshift live sharing: the stand-in's superuser signs in, to let the window's user make an external schema", false, OpenConnection.message(error))
            return
        }
        let dialect = RedshiftDialect()
        let privilege = "SELECT 1 WHERE has_database_privilege(\(RedshiftLiterals.string(user)), \(RedshiftLiterals.string(database)), 'CREATE')"
        let hadCreate = (try? await adminSession.query(privilege, in: database))?.rows.isEmpty == false
        let grant = "CREATE ON DATABASE \(dialect.quoteIdentifier(database))"
        /// The schema goes with its catalog database and table, dropped by its owner, else by the superuser.
        func cleanUp() async {
            let drop = "DROP SCHEMA IF EXISTS \(schema) DROP EXTERNAL DATABASE CASCADE"
            if (try? await run.session.execute(drop, in: database)) == nil { _ = try? await adminSession.execute(drop, in: database) }
            if !hadCreate { _ = try? await adminSession.execute("REVOKE \(grant) FROM \(dialect.quoteIdentifier(user))", in: database) }
            await adminSession.disconnect()
        }
        do {
            if !hadCreate { _ = try await adminSession.execute("GRANT \(grant) TO \(dialect.quoteIdentifier(user))", in: database) }
            var schemaDraft = RedshiftExternalSchemaDraft(name: schema, source: .dataCatalog)
            schemaDraft.database = lake
            schemaDraft.createsExternalDatabase = true
            var tableDraft = RedshiftExternalTableDraft(schema: schema, name: "clicks", columns: [RedshiftExternalColumnDraft(name: "id", type: "integer")])
            tableDraft.location = "s3://pugshop-lake/clicks/"
            for statement in schemaDraft.createChange().statements + tableDraft.createChange().statements {
                _ = try await run.session.execute(statement, in: database)
            }
        } catch {
            check("redshift live sharing: the window's user makes an AWS Glue Data Catalog schema with a Parquet table on the stand-in", false, OpenConnection.message(error))
            await cleanUp()
            return
        }

        let tool = run.controller.openRedshiftExternalSchemas(in: database, on: run.open, selecting: schema, table: "clicks")
        tool.start()
        let opened = await waitFor(20) { tool.selectedTable?.name == "clicks" && !tool.isReadingDetails }
        let table = "\(schema).clicks"
        if opened {
            tool.setProperties()
        }
        if opened, let (flow, form) = await sharingForm(RedshiftExternalPropertiesForm.self) {
            form.properties = [RedshiftExternalProperty(key: "numRows", value: "1200"), RedshiftExternalProperty(key: "skip.header.line.count", value: "1")]
            let (review, statements, _, ran) = await reviewAndRun(flow)
            let shown = await waitFor(20) { tool.selectedTable?.parameters["numRows"] == "1200" && tool.selectedTable?.parameters["skip.header.line.count"] == "1" }
            check("redshift live sharing: Set Table Properties… sets an external table's properties on its own, outside a transaction, and the tab reads them back from SVV_EXTERNAL_TABLES",
                  ran && shown && statements == ["ALTER TABLE \(table) SET TABLE PROPERTIES ('numRows'='1200', 'skip.header.line.count'='1')"]
                      && review?.change.mode == .eachOnItsOwn,
                  "\(statements) \(tool.selectedTable?.parameters ?? [:]) \(review?.problem ?? "")")
            await sheetClosed(run.controller)
        } else {
            check("redshift live sharing: Set Table Properties… opens its sheet on the table made", false,
                  opened ? (RelationalFormFlow.shown.map { "\(type(of: $0.form))" } ?? "no sheet") : tool.detailsProblem ?? tool.reading.problem ?? "the table wasn't shown")
        }

        if opened {
            tool.setFileFormat()
        }
        if opened, let (flow, form) = await sharingForm(RedshiftExternalFileFormatForm.self) {
            let started = form.current
            form.format = .textFile
            let (review, statements, _, ran) = await reviewAndRun(flow)
            let shown = await waitFor(20) { tool.selectedTable?.fileFormat == .textFile }
            check("redshift live sharing: Set File Format… starts at the table's format and sets another on its own, outside a transaction, and the tab reads it back from SVV_EXTERNAL_TABLES",
                  ran && shown && started == .parquet && statements == ["ALTER TABLE \(table) SET FILE FORMAT TEXTFILE"] && review?.change.mode == .eachOnItsOwn,
                  "\(started) \(statements) \(tool.selectedTable?.inputFormat ?? "") \(review?.problem ?? "")")
            await sheetClosed(run.controller)
        } else {
            check("redshift live sharing: Set File Format… opens its sheet on the table made", false,
                  opened ? (RelationalFormFlow.shown.map { "\(type(of: $0.form))" } ?? "no sheet") : tool.detailsProblem ?? tool.reading.problem ?? "the table wasn't shown")
        }
        run.controller.workspace.closeTabs { $0.model === tool }
        await cleanUp()
    }
}
#endif
