#if DEBUG
import AppKit
import PuggleDBKit

/// The Table area's self-test checks in a MySQL window: table tabs on a real server (a page read with its details, what
/// can be changed, generated columns, ENUM and SET labels, the filter bar read into the builder, foreign keys, edits
/// submitted together and read back, a table without a key), and offline the value editor's pickers. Check names
/// start "mysql table: ". Make only objects named `puggledb_t_…` (in a scratch database of that name), and remove them;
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
        }
        closeMySQLTabs(controller, connection)
    }
}
#endif
