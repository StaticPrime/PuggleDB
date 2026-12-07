#if DEBUG
import AppKit
import PuggleDBKit

/// The Snowflake live self-test's transfer area (SelfTest+SnowflakeLive.swift, `-DBSelfTestSnowflakeAreas transfer`), on
/// the local Snowflake stand-in: SHOP's orders exported to CSV and imported again into a new table, its types in
/// Snowflake's words and its rows sent with array binding; the new table's rows dumped and run back in with Run SQL File…;
/// a script that fails stopping where it did; and tables pasted into the second database, their rows going from table to
/// table inside the account.
extension SelfTest {
    static func checkSnowflakeLiveTransfer(_ run: SnowflakeLiveRun) async {
        let (open, window) = (run.open, run.window)
        run.workspace.closeTabs { _ in true }
        await endTransferSheets(on: window)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB Snowflake transfer \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // Export: ORDERS to CSV.
        let orders = run.ref("ORDERS"), csv = folder.appendingPathComponent("orders.csv")
        guard let export = RelationalExportSheet.show(source: .object(orders, nil), connection: open, over: window) else {
            check("snowflake live transfer: the Export sheet opens on a table", false)
            return
        }
        let previewed = await waitFor(20) { !export.isLoadingPreview && !export.previewRows.isEmpty }
        check("snowflake live transfer: the Export sheet previews a table’s rows under its columns’ names",
              previewed && export.preview.hasPrefix("ID,CUSTOMER_ID,TOTAL,PLACED\n1,2,"), String(export.preview.prefix(120)))
        let exported = await finishTransfer(export.start(to: .file(csv)))
        await endTransferSheets(on: window)
        check("snowflake live transfer: a table is exported to CSV, every row", exported?.documents == 250 && FileManager.default.fileExists(atPath: csv.path),
              "\(exported?.documents ?? -1) rows \(exported?.issues.first?.message ?? "")")

        // Import: the CSV into a new table.
        if let importing = RelationalImportSheet.show(connection: open, database: run.database, schema: "SHOP", table: "ORDERS_CSV", file: csv, over: window) {
            _ = await waitFor(20) { !importing.isReading && importing.columns.count == 4 && importing.tableNames.contains("ORDERS") }
            _ = await waitFor(10) { importing.bulkLoadNote != nil }
            let guessed = Dictionary(importing.columns.map { ($0.name, $0.guessedType) }, uniquingKeysWith: { first, _ in first })
            check("snowflake live transfer: Import guesses a file’s types in Snowflake’s words for a new table, and says its rows go in with array binding",
                  importing.isNewTable && guessed["ID"] == "NUMBER(38,0)" && guessed["PLACED"] == "DATE" && guessed["TOTAL"]?.hasPrefix("NUMBER(") == true
                      && importing.method == .bulkLoad && importing.bulkLoadNote?.contains("array binding") == true,
                  guessed.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", ") + " | \(importing.method) \(importing.bulkLoadNote ?? "no note")")
            let report = await finishTransfer(await importing.start(), seconds: 90)
            await endTransferSheets(on: window)
            let count = await run.value("SELECT COUNT(*) FROM SHOP.ORDERS_CSV")
            let same = await run.value("SELECT COUNT(*) FROM SHOP.ORDERS_CSV C JOIN SHOP.ORDERS O ON O.ID = C.ID AND O.TOTAL = C.TOTAL AND O.PLACED = C.PLACED")
            check("snowflake live transfer: the CSV goes into a new table made from it, every value as it was",
                  report?.documents == 250 && report?.failed == 0 && count == "250" && same == "250",
                  "\(report?.documents ?? -1) rows, \(count ?? "?") there, \(same ?? "?") the same, \(report?.issues.first?.message ?? "")")
        } else {
            check("snowflake live transfer: the Import sheet opens on the CSV", false)
        }

        await checkSnowflakeLiveDump(run, folder: folder)
        await checkSnowflakeLivePaste(run)
        run.workspace.treeSelection = .connection(open.id)
    }

    /// The imported table's rows dumped as INSERT statements, the table emptied, and the dump run back in.
    private static func checkSnowflakeLiveDump(_ run: SnowflakeLiveRun, folder: URL) async {
        let (open, window) = (run.open, run.window)
        let table = run.ref("ORDERS_CSV"), file = folder.appendingPathComponent("orders rows.sql")
        guard let dump = RelationalDumpSheet.show(scope: .objects([table]), connection: open, over: window) else {
            check("snowflake live transfer: the dump sheet opens on a table", false)
            return
        }
        dump.includesDefinitions = false
        let report = await finishTransfer(dump.start(to: file), seconds: 90)
        await endTransferSheets(on: window)
        let script = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("snowflake live transfer: a table’s rows are dumped as INSERT statements, by the table’s full name",
              report != nil && script.contains("INSERT INTO") && script.contains(run.database) && !script.contains("CREATE TABLE"),
              "\(report?.issues.first?.message ?? "") \(String(script.prefix(200)))")

        let emptied = await run.execute(["TRUNCATE TABLE SHOP.ORDERS_CSV"])
        if let restore = RelationalRunScriptSheet.show(connection: open, database: run.database, file: file, over: window) {
            _ = restore.run()
            _ = await waitFor(120) { restore.phase != .running && restore.phase != .setup }
            let count = await run.value("SELECT COUNT(*) FROM SHOP.ORDERS_CSV")
            check("snowflake live transfer: Run SQL File… runs the dump back in, statement by statement",
                  emptied && restore.phase == .finished && restore.failed == 0 && restore.ran > 0 && count == "250",
                  "\(restore.phase), \(restore.ran) ran, \(restore.failed) failed, \(count ?? "?") rows: \(restore.entries.first { $0.error != nil }?.error ?? "")")
            await endTransferSheets(on: window)
        } else {
            check("snowflake live transfer: Run SQL File… opens on the dump", false)
        }

        let failing = folder.appendingPathComponent("failing.sql")
        try? Data("SELECT 1;\nSELECT * FROM SHOP.NO_SUCH_TABLE;\nSELECT 2;\n".utf8).write(to: failing)
        if let stopping = RelationalRunScriptSheet.show(connection: open, database: run.database, file: failing, over: window) {
            _ = stopping.run()
            _ = await waitFor(60) { stopping.phase != .running && stopping.phase != .setup }
            let error = stopping.entries.first { $0.error != nil }
            check("snowflake live transfer: a script that fails stops at the failing statement, saying Snowflake’s error and its line",
                  stopping.ran == 1 && stopping.failed == 1 && error?.line == 2 && error?.error?.isEmpty == false,
                  "\(stopping.phase), \(stopping.ran) ran, \(stopping.failed) failed: line \(error?.line ?? -1) \(error?.error ?? "")")
            await endTransferSheets(on: window)
        } else {
            check("snowflake live transfer: Run SQL File… opens on a script that fails", false)
        }
    }

    /// ORDERS and CUSTOMERS pasted into the second database's PUBLIC: one account, so each copy is an INSERT … SELECT there.
    private static func checkSnowflakeLivePaste(_ run: SnowflakeLiveRun) async {
        let (open, window) = (run.open, run.window)
        let tables = [run.ref("ORDERS"), run.ref("CUSTOMERS")]
        let customers = await run.value("SELECT COUNT(*) FROM SHOP.CUSTOMERS")
        let clipboard = RelationalTableClipboard(connection: open, tables: tables)
        guard let paste = RelationalPasteTablesSheet.show(clipboard, into: open, database: run.other, schema: "PUBLIC", over: window) else {
            check("snowflake live transfer: the Paste Tables sheet opens", false)
            return
        }
        _ = await waitFor(10) { paste.setupProblem == nil }
        let report = await finishTransfer(paste.run(), seconds: 90)
        await endTransferSheets(on: window)
        let copied = await run.value("SELECT COUNT(*) FROM \(run.other).PUBLIC.ORDERS")
        let copiedCustomers = await run.value("SELECT COUNT(*) FROM \(run.other).PUBLIC.CUSTOMERS")
        let same = await run.value("SELECT COUNT(*) FROM \(run.other).PUBLIC.ORDERS C JOIN SHOP.ORDERS O ON O.ID = C.ID AND O.TOTAL = C.TOTAL")
        check("snowflake live transfer: tables paste into another database of the account with their rows, copied inside Snowflake",
              report?.failed == 0 && copied == "250" && same == "250" && copiedCustomers == customers && customers != nil,
              "\(report?.documents ?? -1) rows, \(copied ?? "?") orders (\(same ?? "?") the same), \(copiedCustomers ?? "?") of \(customers ?? "?") customers, "
                  + (report?.issues.first?.message ?? ""))
    }
}
#endif
