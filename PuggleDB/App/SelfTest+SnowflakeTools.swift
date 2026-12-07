#if DEBUG
import AppKit
import PuggleDBKit

/// sf-tools' Snowflake checks, in the Snowflake window against the made-up account (`SampleSnowflake`, its plan answers in
/// `SampleSnowflake+Tools`): plans estimated and actual, plan files and Compare Plans, Query Code's languages, and the
/// transfers (an export, a copy inside the account, the transfer sheets' choices). Check names start "snowflake".
extension SelfTest {
    static func checkSnowflakeTools(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        await checkSnowflakePlans(controller, open: open)
        checkSnowflakeQueryCode(open)
        await checkSnowflakeTransfers(open)
    }

    private static func checkSnowflakeQueryCode(_ open: RelationalOpenConnection) {
        let support = open.consoleSupport
        let languages = support?.queryCodeLanguages.map(\.title) ?? []
        let python = support?.queryCode(sql: "SELECT * FROM CUSTOMERS WHERE ID = ?", parameters: [RelationalParameter(value: "1", type: nil)],
                                        connection: open.saved, database: "SHOP", language: "python") ?? ""
        let go = support?.queryCode(sql: "SELECT 1", parameters: [], connection: open.saved, database: "SHOP", language: "go") ?? ""
        check("snowflake query code: Query Code writes Python, JavaScript, Java, C#, Go and PHP with Snowflake’s drivers, signing in with the password "
              + "from SNOWFLAKE_PASSWORD and starting in the console’s database",
              languages == ["Python", "JavaScript (Node.js)", "Java", "C#", "Go", "PHP"] && python.contains("snowflake.connector.connect(")
                  && python.contains("password=os.environ[\"SNOWFLAKE_PASSWORD\"]") && python.contains("database=\"SHOP\"")
                  && python.contains("PARAMETERS = (\"1\",)") && go.contains("github.com/snowflakedb/gosnowflake") && !python.contains("\"pw\""),
              languages.joined(separator: ", "))
    }

    private static func checkSnowflakeTransfers(_ open: RelationalOpenConnection) async {
        guard let session = open.session else { return }
        let choices = RelationalTransferChoices.choices(for: .snowflake)
        check("snowflake transfers: the transfer sheets offer Snowflake’s types, PUBLIC for a new table, AUTOINCREMENT and a note on array binding",
              choices.columnTypes.contains("TIMESTAMP_NTZ") && choices.defaultSchema == "PUBLIC" && choices.identityName == "AUTOINCREMENT"
                  && choices.importSupport != nil)
        let customers = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CUSTOMERS")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("SelfTest-Snowflake-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: file) }
        let exported = try? await RelationalExportJob(source: .object(customers, nil), format: .csv(CSVExportOptions()), destination: .file(file))
            .run(session: session)
        let lines = (try? String(contentsOf: file, encoding: .utf8))?.split(whereSeparator: \.isNewline) ?? []
        check("snowflake transfers: Export writes a table’s rows to a CSV file", exported?.documents == 3 && lines.count == 4, "\(lines.count) lines")

        SampleSnowflake.recorder.clear()
        let copied: TransferReport?
        do {
            copied = try await RelationalTableCopy(sources: [customers], targetDatabase: "SHOP", targetSchema: "PUBLIC", renames: [customers: "CUSTOMERS_COPY"])
                .run(from: session, to: session)
        } catch {
            copied = nil
            check("snowflake transfers: Paste Tables copies a table", false, error.localizedDescription)
        }
        let sent = SampleSnowflake.recorder.sentSQL
        if let copied {
            check("snowflake transfers: Paste Tables inside one account makes the table and fills it with one INSERT … SELECT in Snowflake",
                  copied.failed == 0 && sent.contains { $0.hasPrefix("CREATE TABLE SHOP.PUBLIC.CUSTOMERS_COPY") }
                      && sent.contains { $0.hasPrefix("INSERT INTO SHOP.PUBLIC.CUSTOMERS_COPY (") && $0.hasSuffix(" FROM SHOP.PUBLIC.CUSTOMERS") },
                  sent.joined(separator: " | "))
        }
    }

    private static func checkSnowflakePlans(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        let support = open.planSupport
        check("snowflake plans: a Snowflake connection shows plans, saved as JSON files of PuggleDB’s own",
              support != nil && support?.planFileTypes == [.json] && support?.planFileKind == "Snowflake plan")
        guard let support, let session = open.session else { return }
        func nodes(_ node: RelationalPlanNode?) -> [RelationalPlanNode] { node.map { [$0] + $0.children.flatMap(nodes) } ?? [] }

        SampleSnowflake.recorder.clear()
        let estimated = try? await session.withConnection(to: "SHOP") { connection in
            try await support.explain("SELECT ID, NAME FROM CUSTOMERS WHERE ID = 1", analyze: false, on: connection)
        }
        let operators = estimated?.plan.statements.flatMap { nodes($0.root) } ?? []
        let scan = operators.first { $0.symbol == "tableScan" }
        check("snowflake plans: Show Estimated Plan reads EXPLAIN USING JSON: a scan of CUSTOMERS with the partitions it’s assigned, what it does and its icon",
              estimated?.plan.isActual == false && scan?.object == "SHOP.PUBLIC.CUSTOMERS" && scan?.summary.contains { $0.value == "1 of 4 assigned" } == true
                  && scan.map { support.operatorDescription(of: $0) != nil && support.iconName(of: $0) != nil } == true
                  && SampleSnowflake.recorder.sentSQL.contains("EXPLAIN USING JSON SELECT ID, NAME FROM CUSTOMERS WHERE ID = 1"),
              operators.map(\.symbol).joined(separator: ", "))

        SampleSnowflake.recorder.clear()
        let actual = try? await session.withConnection(to: "SHOP") { connection in
            try await support.explain("DELETE FROM CUSTOMERS WHERE ID = 1", analyze: true, on: connection)
        }
        let sent = SampleSnowflake.recorder.sentSQL
        let ran = ["ALTER SESSION SET USE_CACHED_RESULT = FALSE", "BEGIN", "DELETE FROM CUSTOMERS WHERE ID = 1"].allSatisfy(sent.contains)
            && sent.contains { $0.contains("GET_QUERY_OPERATOR_STATS(") } && sent.contains("ROLLBACK")
        let filter = actual.flatMap { nodes($0.plan.root).first { $0.symbol == "filter" } }
        check("snowflake plans: Show Actual Plan runs the statement in a transaction that’s rolled back, with the result cache off, and reads its operator statistics",
              actual?.plan.isActual == true && actual?.wasRolledBack == true && ran && filter?.actualRows == 1 && filter?.actualRowsRead == 3,
              sent.joined(separator: " | "))

        if let plan = estimated?.plan, let first = plan.statements.first {
            let reread = try? support.plan(fromFile: support.fileData(of: plan))
            let explainText = try? support.plan(fromText: SampleSnowflakeData.explainJSON)
            check("snowflake plans: a plan saves as a file and opens again, EXPLAIN USING JSON’s own text opens too, and a plan matches itself in Compare Plans",
                  reread == plan && explainText?.statements.first?.root?.operation == "Result" && support.isPlanText(SampleSnowflakeData.explainJSON)
                      && !support.compare(first, first, ignoringDatabase: true).isEmpty)
        }
        check("snowflake plans: Include Actual Plan is hidden, as Snowflake sends no plan with a run",
              SnowflakeWindowController.unusedSharedCommands.contains(#selector(RelationalWindowController.toggleActualPlan(_:))))
    }
}
#endif
