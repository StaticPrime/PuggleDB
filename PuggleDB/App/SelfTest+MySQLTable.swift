#if DEBUG
import AppKit
import PuggleDBKit

/// The Table area's self-test checks in a MySQL window: table tabs on a real server (a page read with its details, what
/// can be changed, generated columns, ENUM and SET labels, the filter bar read into the builder, foreign keys, edits
/// submitted together and read back, a table without a key, FLOAT values with every digit), and offline the value
/// editor's pickers and FLOAT conditions. Check names start "mysql table: ". Make only objects named `puggledb_t_…` (in a scratch database of that name), and remove them;
/// leave the window as it was found (tabs closed, the explorer's selection back on the connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: ENUM and SET labels
    /// read from their types, the value editor picking them, and the builder reading the filter bar MySQL's way.
    static func checkMySQLTableOffline(app: AppModel, controller: MySQLWindowController) async {
        let set = RelationalColumnType(name: "set('toys','it''s','apparel')", category: .other)
        let enumeration = RelationalColumnType(name: "enum('pending','paid')", category: .enumeration, enumLabels: ["pending", "paid"])
        check("mysql table: a SET's members are read from its type, an ENUM's labels from the catalog, and both are edited in the value editor",
              set.setMembers == ["toys", "it's", "apparel"] && enumeration.choiceLabels == ["pending", "paid"]
                  && RelationalColumnType(name: "varchar(10)", category: .text).choiceLabels == nil
                  && RelationalResultsGridController.editsInSheet("toys", type: set) && RelationalResultsGridController.editsInSheet("paid", type: enumeration),
              "\(set.setMembers ?? [])")
        let values = MySQLDialect(server: nil).values
        let setEditor = RelationalValueEditorState(column: RelationalGridColumn(column: RelationalColumn(name: "interests", type: set)), value: "toys",
                                                   isDefault: false, canSetDefault: false, values: values, commit: { _ in })
        setEditor.pick("apparel")
        let added = setEditor.text
        setEditor.pick("toys", on: false)
        let enumEditor = RelationalValueEditorState(column: RelationalGridColumn(column: RelationalColumn(name: "status", type: enumeration)), value: nil,
                                                    isDefault: false, canSetDefault: false, values: values, commit: { _ in })
        enumEditor.pick("paid")
        check("mysql table: the value editor picks an ENUM's label, and adds and takes away a SET's members in the type's order",
              added == "toys,apparel" && setEditor.text == "apparel" && setEditor.choosesSeveral && enumEditor.text == "paid" && !enumEditor.isNull
                  && !enumEditor.choosesSeveral, "\(added) → \(setEditor.text); \(enumEditor.text)")
        let read = RelationalTableBuilderReader.reading(RelationalQueryBuilder(), whereClause: "country = 'US' AND vip IS TRUE", orderBy: "name DESC",
                                                        using: MySQLDialect(server: nil))
        check("mysql table: the filter bar is read into the builder MySQL's way, IS TRUE kept", read.root.items.count == 2 && read.sort.count == 1,
              "\(read.root.items.count) conditions, \(read.sort.count) sorts")
        let dialect = MySQLDialect(server: nil)
        let float = RelationalColumnType(name: "float", category: .floatingPoint)
        let filter = dialect.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: "weight", values: ["1.1"]))]), types: ["weight": float])
        let floatRow = RelationalTableBuilderReader.reading(RelationalQueryBuilder(), whereClause: filter, orderBy: "", using: dialect).root.items.first?.condition
        check("mysql table: a condition on a FLOAT compares with the FLOAT that shows the number, and reads back as the number; only a MySQL page with FLOATs asks for every digit",
              filter == "weight = CAST(1.1 AS FLOAT)" && floatRow?.values == ["1.1"] && floatRow?.valuesAreExpressions == false
                  && dialect.asksForExactNumbers([float]) && !dialect.asksForExactNumbers([RelationalColumnType(name: "double", category: .floatingPoint)])
                  && !SQLServerDialect(server: nil).asksForExactNumbers(), "\(filter) → \(floatRow?.values ?? [])")
        let hexTypes: RelationalColumnTypes = ["code": RelationalColumnType(name: "varbinary(16)", category: .binary), "name": RelationalColumnType(name: "varchar(40)", category: .text)]
        let hexRows = RelationalTableBuilderReader.reading(RelationalQueryBuilder(), whereClause: "HEX(code) LIKE '%0A%' AND HEX(name) LIKE '%41%'", orderBy: "",
                                                           using: dialect, types: hexTypes).root.items.compactMap(\.condition)
        check("mysql table: HEX(column) LIKE in the filter bar reads into the builder as a binary column's condition only on a binary column, and stays the SQL as typed on a text one",
              hexRows.map(\.op) == [.contains, .custom], "\(hexRows.map(\.op.rawValue))")
    }

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas table` runs only this area's).
    static func checkMySQLTable(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        await ensureMySQLSample(connection)
        let workspace = controller.workspace
        let customers = workspace.openTable(RelationalObjectRef(database: "pugshop", schema: "", name: "customers"), in: connection)
        customers.startIfNeeded()
        let loaded = await waitFor(20) { customers.details != nil && !customers.isRunning && !customers.grid.rows.isEmpty }
        check("mysql table: a table tab reads the table's details and its first page", loaded && customers.grid.rows.count == 40,
              customers.runError ?? "\(customers.grid.rows.count) rows")
        func column(_ table: RelationalTableModel, _ name: String) -> RelationalGridColumn? { table.grid.columns.first { $0.name == name } }
        check("mysql table: a table with a primary key is edited by its key; a generated column is left to the server",
              customers.editing == .full && column(customers, "name")?.isEditable == true && column(customers, "email_domain")?.isEditable == false
                  && column(customers, "id")?.isPrimaryKey == true, "\(customers.editing)")
        check("mysql table: a SET column's members are its labels to pick from",
              column(customers, "interests")?.type.choiceLabels == ["toys", "treats", "apparel", "travel", "grooming"],
              column(customers, "interests")?.type.name ?? "no column")
        customers.whereClause = "country = 'US'"
        _ = customers.readBarIntoBuilder()
        customers.run()
        let filtered = await waitFor(15) { !customers.isRunning }
        let countryIndex = customers.grid.columnIndex(named: "country")
        let countries = Set(customers.grid.rows.indices.compactMap { row in countryIndex.flatMap { customers.grid.value(row: row, column: $0) } })
        check("mysql table: the filter bar's WHERE runs, and the builder follows it", filtered && countries == ["US"] && customers.builder.root.items.count == 1,
              "\(countries) · \(customers.builder.root.items.count) conditions · \(customers.runError ?? "")")

        let orders = workspace.openTable(RelationalObjectRef(database: "pugshop", schema: "", name: "orders"), in: connection)
        orders.startIfNeeded()
        _ = await waitFor(20) { orders.details != nil && !orders.isRunning && !orders.grid.rows.isEmpty }
        check("mysql table: a foreign key's column leads to the row it points at, and an ENUM column picks from its labels",
              column(orders, "customer_id")?.foreignKey?.table.name == "customers"
                  && column(orders, "status")?.type.choiceLabels == ["pending", "paid", "shipped", "delivered", "cancelled"],
              column(orders, "status")?.type.name ?? "no column")
        workspace.closeTabs { _ in true }

        await withMySQLScratch("table", in: controller, on: connection) { database, session in
            func execute(_ sql: String) async throws { _ = try await session.execute(sql, in: database) }
            try await execute("""
                CREATE TABLE puggledb_t_items (id INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY, name VARCHAR(20) NOT NULL, flags BIT(4) NOT NULL DEFAULT b'0000',
                    kind ENUM('small','large') NOT NULL DEFAULT 'small', name_length INT AS (CHAR_LENGTH(name)) STORED)
                """)
            try await execute("INSERT INTO puggledb_t_items (name) VALUES ('one'), ('two')")
            let items = workspace.openTable(RelationalObjectRef(database: database, schema: "", name: "puggledb_t_items"), in: connection)
            items.startIfNeeded()
            let ready = await waitFor(20) { items.details != nil && !items.isRunning && items.grid.rows.count == 2 }
            guard ready, let name = items.grid.columnIndex(named: "name"), let kind = items.grid.columnIndex(named: "kind"),
                  let flags = items.grid.columnIndex(named: "flags") else {
                check("mysql table: a scratch table opens with its rows", false, items.runError ?? "")
                return
            }
            check("mysql table: values are checked as they're typed: BIT takes binary digits of its width, ENUM its labels",
                  items.grid.problem(with: "2", column: flags) != nil && items.grid.problem(with: "0101", column: flags) == nil
                      && items.grid.problem(with: "medium", column: kind) != nil && items.grid.problem(with: "large", column: kind) == nil)
            _ = items.grid.setValue("uno", row: 0, column: name)
            let added = items.grid.addRow(values: [name: "three", kind: "large", flags: "0101"])
            items.grid.delete(rows: IndexSet(integer: 1))
            let preview = (try? items.previewSQL()) ?? ""
            let submitted = await items.submit()
            let stored = try await session.query("SELECT name, kind, BIN(flags), name_length FROM puggledb_t_items ORDER BY id", in: database).rows
            let lengthIndex = items.grid.columnIndex(named: "name_length")
            let readBack = lengthIndex.flatMap { index in items.grid.rows.indices.compactMap { items.grid.value(row: $0, column: index) }.last }
            check("mysql table: a change, a new row and a deletion are submitted together, shown first as SQL, and read back as stored",
                  submitted && preview.contains("UPDATE") && preview.contains("INSERT") && preview.contains("DELETE")
                      && stored == [["uno", "small", "0", "3"], ["three", "large", "101", "5"]] && readBack == "5" && added >= 0,
                  "\(stored) · \(items.notice?.text ?? "") · \(preview.prefix(200))")

            try await execute("CREATE TABLE puggledb_t_keyless (a INT, b VARCHAR(5))")
            try await execute("INSERT INTO puggledb_t_keyless VALUES (1, 'x'), (1, 'x'), (2, 'y')")
            let keyless = workspace.openTable(RelationalObjectRef(database: database, schema: "", name: "puggledb_t_keyless"), in: connection)
            keyless.startIfNeeded()
            _ = await waitFor(20) { keyless.details != nil && !keyless.isRunning && keyless.grid.rows.count == 3 }
            var banner = ""
            if case .optimistic(let reason) = keyless.editing { banner = reason }
            if let b = keyless.grid.columnIndex(named: "b") { _ = keyless.grid.setValue("z", row: 0, column: b) }
            let changed = await keyless.submit()
            let counts = try await session.query("SELECT SUM(b = 'z'), SUM(b = 'x') FROM puggledb_t_keyless", in: database).rows.first ?? []
            check("mysql table: a table without a key says why in a banner, and a change finds one row by every value it had",
                  !banner.isEmpty && changed && counts == ["1", "1"], "\(banner) · \(counts) · \(keyless.notice?.text ?? "")")

            try await checkMySQLFloats(workspace: workspace, connection: connection, database: database, session: session)
            // MySQL's VECTOR (9 and later); MariaDB's are its own, numbered its own way.
            if !runsMariaDB, (connection.mySQLServerInfo?.version.major ?? 8) >= 9 {
                try await checkMySQLVectors(workspace: workspace, connection: connection, database: database, session: session)
            }
        }
        closeMySQLTabs(controller, connection)
    }

    /// FLOAT columns: every digit in the grid, the value editor, copied rows, the export's preview and its files, and a
    /// console (MySQL's text results round them to 6); a filter by a cell's value finds its row and reads back into the
    /// builder; and a row with a FLOAT key is changed, its key too, and found again, alone among near ones.
    private static func checkMySQLFloats(workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection, database: String,
                                         session: any RelationalSession) async throws {
        func execute(_ sql: String) async throws { _ = try await session.execute(sql, in: database) }
        try await execute("CREATE TABLE puggledb_t_floats (f FLOAT NOT NULL PRIMARY KEY, note VARCHAR(10) NOT NULL, ratio FLOAT NULL, fixed FLOAT(8,3) NULL)")
        try await execute("INSERT INTO puggledb_t_floats VALUES (1.1, 'a', 0.12345679, 1234.5), (1234567, 'b', 16777216, NULL), (1234570, 'c', NULL, NULL)")
        let ref = RelationalObjectRef(database: database, schema: "", name: "puggledb_t_floats")
        let floats = workspace.openTable(ref, in: connection)
        floats.startIfNeeded()
        let ready = await waitFor(20) { floats.details != nil && !floats.isRunning && floats.grid.rows.count == 3 }
        guard ready, let key = floats.grid.columnIndex(named: "f"), let note = floats.grid.columnIndex(named: "note"),
              let ratio = floats.grid.columnIndex(named: "ratio"), let fixed = floats.grid.columnIndex(named: "fixed") else {
            check("mysql table: a FLOAT column shows every digit of its values", false, floats.runError ?? "the table didn’t open")
            return
        }
        /// The row whose note is `text`.
        func row(_ text: String) -> Int? { floats.grid.rows.indices.first { floats.grid.value(row: $0, column: note) == text } }
        func values(_ column: Int) -> [String?] { ["a", "b", "c"].map { text in row(text).flatMap { floats.grid.value(row: $0, column: column) } } }
        let editor = RelationalValueEditorState(column: floats.grid.columns[key], value: row("b").flatMap { floats.grid.value(row: $0, column: key) }, isDefault: false,
                                                canSetDefault: false, values: MySQLDialect(server: nil).values, commit: { _ in })
        check("mysql table: a FLOAT column shows every digit of its values, in the grid, the value editor and copied rows; FLOAT(M,D) its decimals",
              values(key) == ["1.1", "1234567", "1234570"] && values(ratio) == ["0.12345679", "16777216", nil] && values(fixed) == ["1234.500", nil, nil]
                  && editor.text == "1234567" && editor.problem == nil
                  && floats.grid.text(rows: IndexSet(floats.grid.rows.indices), format: .sqlInsert).contains("(1234567, 'b', 16777216, NULL)")
                  && floats.grid.text(rows: IndexSet(floats.grid.rows.indices), format: .csv).contains("1.1,a,0.12345679,1234.500"),
              "\(values(key)) \(values(ratio)) \(values(fixed)) · \(editor.text) \(editor.problem ?? "")")

        // The export's preview and what it writes.
        let preview = try await RelationalExportState.firstRows(of: .object(ref, RelationalTableQuery(object: ref, orderBy: "note")), session: session, limit: 5)
        let csv = try await RelationalExportJob(source: .object(ref, RelationalTableQuery(object: ref, orderBy: "note")), format: .csv(CSVExportOptions()), destination: .text)
            .run(session: session).text ?? ""
        check("mysql table: an export's preview and its file have a FLOAT's every digit",
              preview.1.map { $0.first ?? nil } == ["1.1", "1234567", "1234570"] && csv.contains("\n1234567,b,16777216,"), "\(preview.1) · \(csv)")

        // A console's result, a procedure's too.
        try await execute("CREATE PROCEDURE puggledb_t_weigh() SELECT f FROM puggledb_t_floats ORDER BY note")
        let console = workspace.openConsole(in: connection, database: database, script: "SELECT f, ratio FROM puggledb_t_floats ORDER BY note; CALL puggledb_t_weigh();")
        quietMySQLConsole(console)
        _ = await waitFor(15) { console.connectionState == .ready && console.processID != nil }
        await setMySQLScript(console, console.script)
        await runMySQLConsole(console) { $0.runAll() }
        check("mysql table: a console's results show a FLOAT's every digit, and a procedure's results do",
              console.results.map { $0.rows.map { $0.first ?? nil } } == [["1.1", "1234567", "1234570"], ["1.1", "1234567", "1234570"]]
                  && console.results.first?.rows.map { $0.last ?? nil } == ["0.12345679", "16777216", nil],
              console.results.map { "\($0.rows)" }.joined(separator: " ") + mySQLConsoleTexts(console).joined(separator: " | "))
        workspace.closeTabs { $0.console === console }
        if let tab = workspace.tabs.first(where: { $0.model === floats }) { workspace.selectedTabID = tab.id }

        // Filter by Selection, and the row it finds.
        if let index = row("a") { floats.grid.select(rows: [index], column: key) }
        floats.filterBySelection()
        _ = await waitFor(15) { !floats.whereClause.isEmpty && !floats.isRunning }
        let found = floats.grid.rows.indices.map { floats.grid.value(row: $0, column: note) }
        let condition = floats.builder.root.items.first?.condition
        check("mysql table: Filter by Selection on a FLOAT finds the row showing it, and reads back into the builder as the number",
              found == ["a"] && condition?.column == "f" && condition?.values == ["1.1"] && condition?.valuesAreExpressions == false && floats.builderNote == nil,
              "\(floats.whereClause) → \(found) · \(condition?.values ?? []) \(floats.builderNote ?? "") \(floats.runError ?? "")")
        floats.clearFilter()
        floats.run()
        _ = await waitFor(15) { !floats.isRunning && floats.grid.rows.count == 3 }

        // A row changed by its FLOAT key, and its key changed to one of nine digits; a new row's key read back.
        if let index = row("b") { _ = floats.grid.setValue("0.5", row: index, column: ratio) }
        if let index = row("a") { _ = floats.grid.setValue("0.0100122355", row: index, column: key) }
        _ = floats.grid.addRow(values: [key: "7654321.5", note: "d"])
        let sql = (try? floats.previewSQL()) ?? ""
        let saved = await floats.submit()
        let stored = try await session.query("SELECT note, f + 0e0, ratio + 0e0 FROM puggledb_t_floats ORDER BY note", in: database).rows
        let keys = stored.map { $0[1].flatMap(Double.init).map { Float($0) } }
        check("mysql table: a row with a FLOAT key is changed, rekeyed and read back by its every digit, and its neighbors aren't touched",
              saved && stored.map { $0[0] } == ["a", "b", "c", "d"] && keys == [0.0100122355, 1_234_567, 1_234_570, 7_654_321.5] && stored[1][2] == "0.5"
                  && row("a").flatMap { floats.grid.value(row: $0, column: key) } == "0.0100122355"
                  && row("d").flatMap { floats.grid.value(row: $0, column: key) } == "7654321.5" && sql.contains("CAST(1.1 AS FLOAT)"),
              "\(stored) · \(floats.notice?.text ?? "") · \(sql)")
        // A column that becomes a FLOAT while its table's tab is open.
        try await execute("CREATE TABLE puggledb_t_later (id INT PRIMARY KEY, n DOUBLE)")
        try await execute("INSERT INTO puggledb_t_later VALUES (1, 1234567)")
        let later = workspace.openTable(RelationalObjectRef(database: database, schema: "", name: "puggledb_t_later"), in: connection)
        later.startIfNeeded()
        _ = await waitFor(20) { later.details != nil && !later.isRunning && later.grid.rows.count == 1 }
        try await execute("ALTER TABLE puggledb_t_later MODIFY n FLOAT")
        later.refresh()
        _ = await waitFor(15) { !later.isRunning && later.grid.columns.last?.column.type.name == "float" }
        let reread = later.grid.columnIndex(named: "n").flatMap { later.grid.value(row: 0, column: $0) }
        check("mysql table: a column that became a FLOAT since its tab opened shows every digit on the next refresh",
              reread == "1234567" && later.grid.columns.last?.column.type.name == "float", "\(reread ?? "NULL") \(later.runError ?? "")")
        workspace.closeTabs { $0.model === later }

        let deleted = row("c").map { index -> Bool in
            floats.grid.delete(rows: IndexSet(integer: index))
            return true
        } ?? false
        let removed = await floats.submit()
        let left = try await session.query("SELECT GROUP_CONCAT(note ORDER BY note) FROM puggledb_t_floats", in: database).rows
        check("mysql table: a row with a FLOAT key of seven digits is deleted alone", deleted && removed && left == [["a,b,d"]], "\(left) · \(floats.notice?.text ?? "")")
    }

    /// VECTOR columns (MySQL 9 and later): the grid shows each vector as its numbers (NULL as NULL), the grid and the value
    /// editor check what's typed (a JSON array of numbers, no more than the column holds), a change is saved through
    /// STRING_TO_VECTOR and read back, and filters find their rows: the builder's =, IN, <> (STRING_TO_VECTOR) and
    /// contains (VECTOR_TO_STRING), Filter by Selection (read back into the builder), and a WHERE typed in the bar.
    private static func checkMySQLVectors(workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection, database: String,
                                          session: any RelationalSession) async throws {
        func execute(_ sql: String) async throws { _ = try await session.execute(sql, in: database) }
        try await execute("CREATE TABLE puggledb_t_vectors (id INT PRIMARY KEY, v VECTOR(3))")
        try await execute("INSERT INTO puggledb_t_vectors VALUES (1, STRING_TO_VECTOR('[1,2.5,3]')), (2, NULL)")
        let vectors = workspace.openTable(RelationalObjectRef(database: database, schema: "", name: "puggledb_t_vectors"), in: connection)
        vectors.startIfNeeded()
        let ready = await waitFor(20) { vectors.details != nil && !vectors.isRunning && vectors.grid.rows.count == 2 }
        guard ready, let column = vectors.grid.columnIndex(named: "v"), let gridColumn = vectors.grid.columns.first(where: { $0.name == "v" }) else {
            check("mysql table: a VECTOR column shows each vector as its numbers, and NULL as NULL", false, vectors.runError ?? "the table didn’t open")
            return
        }
        let shown = vectors.grid.value(row: 0, column: column)
        check("mysql table: a VECTOR column shows each vector as its numbers, and NULL as NULL",
              shown == "[1,2.5,3]" && vectors.grid.value(row: 1, column: column) == nil && gridColumn.isEditable,
              "\(shown ?? "NULL") · \(gridColumn.type.name)")
        let editor = RelationalValueEditorState(column: gridColumn, value: shown, isDefault: false, canSetDefault: false, values: MySQLDialect(server: nil).values,
                                                commit: { _ in })
        let opened = editor.text
        editor.text = "[1,2]"
        let fewer = editor.problem
        editor.text = "[1,2,3,4]"
        let more = editor.problem
        editor.text = "one, two"
        let words = editor.problem
        check("mysql table: the grid and the value editor take a vector as a JSON array of numbers, no longer than the column",
              opened == "[1,2.5,3]" && fewer == nil && more != nil && words != nil && vectors.grid.problem(with: "[4,5,6]", column: column) == nil
                  && vectors.grid.problem(with: "[4,5,6,7]", column: column) != nil && vectors.grid.problem(with: "abc", column: column) != nil,
              [more, words].compactMap { $0 }.joined(separator: " | "))

        _ = vectors.grid.setValue("[4,5,6]", row: 1, column: column)
        let preview = (try? vectors.previewSQL()) ?? ""
        let saved = await vectors.submit()
        let stored = try await session.query("SELECT VECTOR_DIM(v), VECTOR_TO_STRING(v) = VECTOR_TO_STRING(STRING_TO_VECTOR('[4,5,6]')) FROM puggledb_t_vectors WHERE id = 2",
                                             in: database).rows.first ?? []
        check("mysql table: a vector typed in the grid is saved through STRING_TO_VECTOR and read back as stored",
              saved && preview.contains("STRING_TO_VECTOR") && stored == ["3", "1"], "\(stored) · \(vectors.notice?.text ?? "") · \(preview.prefix(160))")

        /// The ids of the rows the filter bar's WHERE finds, run as the table runs it.
        func found() async -> [String] {
            vectors.run()
            _ = await waitFor(15) { !vectors.isRunning }
            let idIndex = vectors.grid.columnIndex(named: "id")
            return vectors.grid.rows.indices.compactMap { row in idIndex.flatMap { vectors.grid.value(row: row, column: $0) } }.sorted()
        }
        vectors.editBuilder { $0.add(RelationalCondition(column: "v", op: .equals, values: ["[1,2.5,3]"])) }
        let equal = await found()
        check("mysql table: the builder’s condition on a VECTOR column finds its row", equal == ["1"] && vectors.runError == nil,
              "\(vectors.whereClause) → \(equal) \(vectors.runError ?? "")")

        // The builder's other comparisons: IN and <> compare vectors (STRING_TO_VECTOR), contains reads the column as
        // text (VECTOR_TO_STRING, which writes 2.5 as 2.50000e+00).
        var outcomes: [String] = []
        for (condition, expected) in [(RelationalCondition(column: "v", op: .isIn, values: ["[1,2.5,3]", "[4,5,6]"]), ["1", "2"]),
                                      (RelationalCondition(column: "v", op: .notEquals, values: ["[1,2.5,3]"]), ["2"]),
                                      (RelationalCondition(column: "v", op: .contains, values: ["2.5"]), ["1"])] {
            vectors.editBuilder { $0.clear(); $0.add(condition) }
            let rows = await found()
            if rows != expected || vectors.runError != nil { outcomes.append("\(vectors.whereClause) → \(rows) \(vectors.runError ?? "")") }
        }
        check("mysql table: the builder’s IN and <> compare vectors, and contains finds a number in a vector’s text", outcomes.isEmpty,
              outcomes.joined(separator: " | "))

        // Filter by Selection on a vector cell writes the comparison into the filter bar, which reads back into the
        // builder as the same condition; a WHERE typed in the bar with the vector functions runs as it's typed.
        vectors.clearFilter()
        _ = await found()
        let idColumn = vectors.grid.columnIndex(named: "id")
        if let row = vectors.grid.rows.indices.first(where: { row in idColumn.flatMap { vectors.grid.value(row: row, column: $0) } == "1" }) {
            vectors.grid.select(rows: [row], column: column)
        }
        vectors.filterBySelection()
        _ = await waitFor(15) { !vectors.whereClause.isEmpty && !vectors.isRunning }
        let bySelection = await found()
        let readBack = vectors.builder.root.items.compactMap { item -> RelationalCondition? in
            if case .condition(let condition) = item { return condition }
            return nil
        }
        check("mysql table: Filter by Selection on a vector compares it with STRING_TO_VECTOR, finds its row, and reads back into the builder",
              vectors.whereClause.contains("STRING_TO_VECTOR") && bySelection == ["1"] && vectors.builderNote == nil
                  && readBack.count == 1 && readBack.first?.column == "v" && readBack.first?.op == .equals && readBack.first?.values == ["[1,2.5,3]"],
              "\(vectors.whereClause) → \(bySelection) · builder: \(readBack.map { "\($0.column) \($0.op.rawValue) \($0.values)" }) \(vectors.builderNote ?? "")")
        vectors.whereClause = "VECTOR_TO_STRING(`v`) LIKE '%4.00000e+00%' OR `v` = STRING_TO_VECTOR('[1,2.5,3]')"
        let typedReadsBack = vectors.readBarIntoBuilder()
        let typed = await found()
        check("mysql table: a WHERE typed in the filter bar with VECTOR_TO_STRING and STRING_TO_VECTOR runs, and the builder follows it",
              typed == ["1", "2"] && typedReadsBack && vectors.runError == nil,
              "\(vectors.whereClause) → \(typed) \(vectors.runError ?? "") \(vectors.builderNote ?? "")")
        vectors.clearFilter()
    }
}
#endif
