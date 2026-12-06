#if DEBUG
import AppKit
import PuggleDBKit
import UniformTypeIdentifiers

/// The Plans area's self-test checks in a MySQL window: estimated and actual plans from a real server in the shared plan
/// views, their steps' warnings, icons and descriptions, plan files, comparing two plans, a console's own EXPLAIN, and
/// what EXPLAIN doesn't take; offline, a saved plan read back, and rows found against those expected. Check names start
/// "mysql plans: ". Leave the window as it was found (tabs closed, the explorer's selection back on the connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: an EXPLAIN ANALYZE
    /// tree read into steps with their icons, descriptions and warnings, a plan file read back, and what MySQL's plans
    /// don't have.
    static func checkMySQLPlansOffline(app: AppModel, controller: MySQLWindowController) async {
        let dialect = MySQLDialect(server: nil)
        let tree = """
            -> Filter: (customers.country = 'US')  (cost=4.25 rows=4) (actual time=0.0512..0.0791 rows=12 loops=1)
                -> Table scan on customers  (cost=4.25 rows=40) (actual time=0.0471..0.0703 rows=40 loops=1)
            """
        guard let plan = try? dialect.plan(fromText: tree) else {
            check("mysql plans: a saved EXPLAIN ANALYZE tree is read into its steps", false)
            return
        }
        let nodes = plan.nodes
        check("mysql plans: a saved EXPLAIN ANALYZE tree is read into its steps, with what each did, an icon and a sentence for each",
              plan.isActual && nodes.map(\.symbol) == ["filter", "tableScan"] && nodes.last?.actualRows == 40
                  && nodes.allSatisfy { dialect.iconName(of: $0) != nil && dialect.operatorDescription(of: $0) != nil },
              nodes.map { "\($0.symbol) \($0.actualRows ?? -1)" }.joined(separator: ", "))
        check("mysql plans: a table scan is flagged as a step to look at", nodes.last?.warnings.isEmpty == false,
              nodes.last?.warnings.map(\.kind).joined(separator: ", ") ?? "no step")
        let reread = try? dialect.plan(fromFile: dialect.fileData(of: plan))
        check("mysql plans: a plan saved as a .json file reads back the same", dialect.planFileExtension == "json" && reread?.nodes.count == 2
                  && reread?.isActual == true)
        let types = RelationalWindowController.planFileTypes(dialect)
        let savedFile = UTType(filenameExtension: dialect.planFileExtension) ?? .data
        check("mysql plans: Open Plan File… and Compare Plans offer the .json files MySQL’s and MariaDB’s plans are saved as, and save as JSON",
              types.first == .json && types.contains { savedFile.conforms(to: $0) }, types.map(\.identifier).joined(separator: ", "))
        check("mysql plans: two plans of the same shape match step for step", !dialect.compare(plan.statements[0], plan.statements[0], ignoringDatabase: true).isEmpty)
        check("mysql plans: MySQL keeps no plans by number and shows no live statistics, so those commands stay out",
              dialect.storedPlansName == nil && [#selector(RelationalWindowController.toggleActualPlan(_:)),
                                                 #selector(RelationalWindowController.toggleLiveQueryStatistics(_:))]
                  .allSatisfy { MySQLWindowController.unusedSharedCommands.contains($0) && !controller.canPerform($0) })
        checkMySQLPlanRows(dialect)
    }

    /// Rows found against those expected: MySQL's loops count on both sides, and a step it gives no estimate for, or one
    /// that never ran, isn't compared.
    private static func checkMySQLPlanRows(_ dialect: MySQLDialect) {
        let tree = """
            -> Sort: n DESC  (actual time=0.0633..0.0634 rows=31 loops=1)
                -> Nested loop inner join  (cost=54.2 rows=120) (actual time=0.0384..0.0927 rows=115 loops=1)
                    -> Table scan on o  (cost=12.2 rows=120) (actual time=0.0143..0.0186 rows=115 loops=1)
                    -> Single-row index lookup on c using PRIMARY (id=o.customer_id)  (cost=0.251 rows=1) (actual time=368e-6..384e-6 rows=1 loops=115)
                    -> Index lookup on i using fk (order_id=o.id)  (cost=0.26 rows=25) (never executed)
            """
        let nodes = (try? dialect.plan(fromText: tree))?.nodes ?? []
        let rows = nodes.map { RelationalPlanNodeText.actualOfEstimated($0, live: nil) ?? "nothing" }
        let flagged = nodes.compactMap(RelationalPlanText.misestimate)
        let other = RelationalPlanNode(id: 1, operation: "Clustered Index Seek", estimatedRows: 1, estimatedExecutions: 10, actualRows: 1, actualExecutions: 12)
        check("mysql plans: rows found and expected both count every loop; a step without an estimate, or that never ran, says only its rows and isn’t a warning (SQL Server’s plans count the executions they estimated)",
              rows == ["31 rows", "115 of 120 (95%)", "115 of 120 (95%)", "115 of 115 (100%)", "0 rows"] && flagged.isEmpty
                  && RelationalPlanNodeText.actualOfEstimated(other, live: nil) == "12 of 10 (120%)", rows.joined(separator: " · ") + " / " + flagged.joined(separator: " "))
    }

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas plans` runs only this area's).
    static func checkMySQLPlans(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        await ensureMySQLSample(connection)
        let workspace = controller.workspace
        guard let support = connection.planSupport, let session = connection.session else {
            check("mysql plans: a MySQL connection has plans", false)
            return
        }
        let join = "SELECT customers.name, orders.status FROM customers JOIN orders ON orders.customer_id = customers.id WHERE orders.note IS NULL "
            + "ORDER BY orders.ordered_at"
        do {
            let estimated = try await session.withConnection(to: "pugshop") { try await support.explain(join, analyze: false, on: $0) }
            let actual = try await session.withConnection(to: "pugshop") { try await support.explain(join, analyze: true, on: $0) }
            let steps = estimated.plan.nodes
            check("mysql plans: an estimated plan reads the server's JSON into steps: the tables, the join, the sort, and what to look at",
                  !estimated.plan.isActual && steps.contains { $0.object == "customers" } && steps.contains { $0.object == "orders" }
                      && steps.contains { $0.symbol == "nestedLoop" || $0.symbol == "hashJoin" } && steps.contains { !$0.warnings.isEmpty },
                  steps.map { "\($0.symbol)\($0.object.map { " " + $0 } ?? "")\($0.warnings.isEmpty ? "" : " !")" }.joined(separator: ", "))
            check("mysql plans: an actual plan runs the statement in a transaction that's rolled back, with each step's rows and time",
                  actual.plan.isActual && actual.wasRolledBack && actual.plan.nodes.contains { ($0.actualRows ?? 0) > 0 && $0.actualTimeMs != nil },
                  actual.plan.nodes.map { "\($0.symbol) \($0.actualRows ?? -1)" }.joined(separator: ", "))
            check("mysql plans: every step has an icon and a sentence saying what it does",
                  (steps + actual.plan.nodes).allSatisfy { support.iconName(of: $0) != nil && support.operatorDescription(of: $0) != nil },
                  (steps + actual.plan.nodes).filter { support.iconName(of: $0) == nil }.map(\.symbol).joined(separator: ", "))
            let reread = try support.plan(fromFile: support.fileData(of: estimated.plan))
            check("mysql plans: a plan saved as a file reads back with the same steps", reread.nodes.count == steps.count && !reread.isActual)
            let matches = support.compare(estimated.plan.statements[0], actual.plan.statements[0], ignoringDatabase: true)
            check("mysql plans: an estimated and an actual plan of one statement are compared step for step", !matches.isEmpty, "\(matches.count) regions")
            let tab = workspace.openPlan(actual.plan, title: "Actual Plan", in: connection, rolledBack: true, batch: join, database: "pugshop")
            check("mysql plans: a plan opens in a tab of its own in the shared plan view",
                  workspace.selectedTab?.model === tab && tab.document.plan?.nodes.count == actual.plan.nodes.count)
        } catch {
            check("mysql plans: the server explains a join, estimated and actual", false, OpenConnection.message(error))
        }
        do {
            _ = try await session.withConnection(to: "pugshop") { try await support.explain("SHOW TABLES", analyze: false, on: $0) }
            check("mysql plans: a statement EXPLAIN doesn't take is refused with a sentence, before anything is sent", false)
        } catch {
            check("mysql plans: a statement EXPLAIN doesn't take is refused with a sentence, before anything is sent", error is MySQLPlanError,
                  OpenConnection.message(error))
        }
        // MariaDB writes its plans as JSON, having no tree.
        let console = workspace.openConsole(in: connection, database: "pugshop",
                                            script: "EXPLAIN FORMAT=\(runsMariaDB ? "JSON" : "TREE") SELECT * FROM customers WHERE country = 'US';")
        quietMySQLConsole(console)
        _ = await waitFor(15) { console.connectionState == .ready }
        await runMySQLConsole(console) { $0.runAll() }
        let cell = console.results.first?.rows.first?.first ?? nil
        check("mysql plans: a console's own EXPLAIN stays in its results, where its cell opens as a plan",
              console.results.count == 1 && cell.map(support.isPlanText) == true && (cell.flatMap { try? support.plan(fromText: $0) })?.nodes.isEmpty == false,
              mySQLConsoleTexts(console).joined(separator: " | "))

        // A plain EXPLAIN writes the session's explain_format: a tree where it's TREE (MySQL 9's sessions), whose one
        // cell opens as a plan through its Open Plan, as JSON's does; the traditional table elsewhere, kept as rows.
        let format = await mySQLValue("SELECT @@SESSION.explain_format", session: session)?.uppercased() ?? "TRADITIONAL"
        print("SELFTEST NOTE a plain EXPLAIN writes explain_format \(format)")
        await setMySQLScript(console, "EXPLAIN SELECT * FROM customers WHERE country = 'US';")
        await runMySQLConsole(console) { $0.runAll() }
        let plain = console.results.first
        if let plain, plain.columns.count == 1 {
            let earlier = Set(workspace.tabs.compactMap { $0.model as? RelationalPlanTabModel }.map(ObjectIdentifier.init))
            console.openPlan(inCellOf: plain, row: 0, column: 0)
            var opened: RelationalPlanTabModel?
            _ = await waitFor(10) {
                opened = workspace.tabs.compactMap { $0.model as? RelationalPlanTabModel }.first { !earlier.contains(ObjectIdentifier($0)) }
                return opened?.document.plan != nil
            }
            let steps = opened?.document.plan?.nodes ?? []
            let text = plain.rows.first?.first ?? nil
            let lines = (text ?? "").split(whereSeparator: \.isNewline).filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("->") }.count
            check("mysql plans: a plain EXPLAIN in a tree or JSON gives one cell that its Open Plan opens in a plan tab, every step kept",
                  format != "TRADITIONAL" && text.map(support.isPlanText) == true && !steps.isEmpty && (format != "TREE" || steps.count == lines)
                      && steps.contains { $0.object == "customers" },
                  "explain_format \(format): \(steps.count) steps for \(lines) lines · " + (opened == nil ? "no plan tab · " : "") + mySQLConsoleTexts(console).joined(separator: " | "))
        } else {
            check("mysql plans: a plain EXPLAIN in the traditional format gives its table, kept in the console’s results as rows",
                  format == "TRADITIONAL" && plain.map { support.isPlanColumns($0.columns) && $0.rowCount > 0 } == true,
                  "explain_format \(format): " + (plain.map { $0.columns.map(\.name).joined(separator: ", ") } ?? mySQLConsoleTexts(console).joined(separator: " | ")))
        }
        closeMySQLTabs(controller, connection)
    }
}
#endif
