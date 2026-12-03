import Foundation
import Testing
@testable import PuggleDBKit

/// A table tab’s changes as MySQL: by key, or optimistically by the whole row with LIMIT 1, with the casts MySQL’s own
/// conversions would get wrong, and a SELECT after each change that reads the row back as stored.
@Suite("MySQL row changes", .timeLimit(.minutes(1)))
struct MySQLRowChangeTests {
    private let dialect = MySQLDialect(server: MySQLQueryServers.mysql80)

    private func statements(_ changes: RelationalRowChanges, _ details: RelationalTableDetails = MySQLQueryTables.ordersDetails(),
                            literals: Bool = false) throws -> [(sql: String, parameters: [RelationalParameter])] {
        try dialect.rowChangeStatements(changes, table: details, literals: literals)
    }

    private static func key(_ values: [String: String?]) -> RelationalRowChanges.RowKey {
        RelationalRowChanges.RowKey(values: values)
    }

    @Test("An update sets its columns by ? in the table’s order, finds the row by its key cast to the key’s kind, and reads it back: catches a key compared as a double")
    func updateByKey() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "7"]): ["total": "12.50", "name": "Pug"]])
        let result = try statements(changes)
        #expect(result.count == 2)
        guard result.count == 2 else { return }
        #expect(result[0].sql == "UPDATE `shop`.`orders` SET `name` = ?, `total` = ? WHERE `id` = CAST(? AS UNSIGNED)")
        #expect(result[0].parameters.map(\.value) == ["Pug", "12.50", "7"])
        #expect(result[0].parameters.allSatisfy { $0.name == nil && $0.type == nil })
        #expect(result[1].sql == "SELECT * FROM `shop`.`orders` WHERE `id` = CAST(? AS UNSIGNED)")
        #expect(result[1].parameters.map(\.value) == ["7"])
    }

    @Test("An edit of the key reads the row back by its new key, and NULL is written as NULL: catches a read-back that finds nothing after the key changed")
    func updateOfTheKey() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "7"]): ["id": "8", "name": nil]])
        let result = try statements(changes)
        #expect(result.map(\.sql) == ["UPDATE `shop`.`orders` SET `id` = ?, `name` = NULL WHERE `id` = CAST(? AS UNSIGNED)",
                                       "SELECT * FROM `shop`.`orders` WHERE `id` = CAST(? AS UNSIGNED)"])
        #expect(result.map { $0.parameters.map(\.value) } == [["8", "7"], ["8"]])
    }

    @Test("Values are converted where MySQL’s own conversion goes wrong: bytes from hex, bits from binary digits, booleans as 1 or 0, points from WKT: catches 0x… stored as its characters")
    func conversions() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "7"]): ["data": "0x0A0B", "flags": "00000101", "active": "true", "place": "SRID=4326;POINT(1 2)",
                                                                             "doc": "{\"a\": 1}"]])
        let update = try statements(changes)[0]
        #expect(update.sql == "UPDATE `shop`.`orders` SET `data` = UNHEX(?), `flags` = CAST(CONV(?, 2, 10) AS UNSIGNED), `doc` = ?, `place` = ST_GeomFromText(?, 4326), "
            + "`active` = ? WHERE `id` = CAST(? AS UNSIGNED)")
        #expect(update.parameters.map(\.value) == ["0A0B", "00000101", "{\"a\": 1}", "POINT(1 2)", "1", "7"])
        let preview = try statements(changes, literals: true)[0].sql
        #expect(preview == "UPDATE `shop`.`orders` SET `data` = 0x0A0B, `flags` = b'00000101', `doc` = '{\"a\": 1}', `place` = ST_GeomFromText('POINT(1 2)', 4326), "
            + "`active` = 1 WHERE `id` = 7")
    }

    @Test("Generated columns are never set, and an update of only those is dropped: catches an UPDATE the server refuses with 3105")
    func generatedColumns() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "7"]): ["doubled": "4"], Self.key(["id": "9"]): ["name": "x", "doubled": "4"]])
        let result = try statements(changes)
        #expect(result.count == 2 && result[0].sql == "UPDATE `shop`.`orders` SET `name` = ? WHERE `id` = CAST(? AS UNSIGNED)")
    }

    @Test("Deletes go first, then updates, then inserts, each key in a steady order: catches an insert colliding with a row deleted in the same save")
    func order() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "2"]): ["name": "b"]], inserts: [["name": "c"]], deletes: [Self.key(["id": "3"]), Self.key(["id": "1"])])
        let result = try statements(changes)
        #expect(result.map { $0.sql.prefix(6) } == ["DELETE", "DELETE", "UPDATE", "SELECT", "INSERT", "SELECT"])
        #expect(result[0].parameters.first?.value == "1" && result[1].parameters.first?.value == "3")
        #expect(result[0].sql == "DELETE FROM `shop`.`orders` WHERE `id` = CAST(? AS UNSIGNED)")
    }

    @Test("An insert leaves out defaults, generated columns and an AUTO_INCREMENT key without a value, and reads the row back by LAST_INSERT_ID(): catches a new row shown without its key")
    func inserts() throws {
        let changes = RelationalRowChanges(inserts: [["name": "Pug", "total": "1.00", "doubled": "2", "id": nil, "created": "x"], [:]],
                                           insertDefaults: [["created"], []])
        let result = try statements(changes)
        #expect(result.map(\.sql) == [
            "INSERT INTO `shop`.`orders` (`name`, `total`) VALUES (?, ?)",
            "SELECT * FROM `shop`.`orders` WHERE `id` = LAST_INSERT_ID()",
            "INSERT INTO `shop`.`orders` () VALUES ()",
            "SELECT * FROM `shop`.`orders` WHERE `id` = LAST_INSERT_ID()",
        ])
        #expect(result[0].parameters.map(\.value) == ["Pug", "1.00"])
    }

    @Test("An insert that gives its key reads the row back by that key, and a table without AUTO_INCREMENT or a full key isn’t read back: catches LAST_INSERT_ID() finding another row")
    func insertReadBack() throws {
        let given = try statements(RelationalRowChanges(inserts: [["id": "42", "name": "x"]]))
        #expect(given.map(\.sql) == ["INSERT INTO `shop`.`orders` (`id`, `name`) VALUES (?, ?)", "SELECT * FROM `shop`.`orders` WHERE `id` = CAST(? AS UNSIGNED)"])
        #expect(given[1].parameters.map(\.value) == ["42"])
        let plain = MySQLQueryTables.ordersDetails(autoIncrement: false)
        let keyless = try statements(RelationalRowChanges(inserts: [["name": "x"]]), plain)
        #expect(keyless.map(\.sql) == ["INSERT INTO `shop`.`orders` (`name`) VALUES (?)"])
    }

    @Test("A table without a key finds the row by every comparable value, text exactly, and changes at most one row, saying so: catches an edit that lands on a row that only looks alike")
    func withoutKey() throws {
        let details = MySQLQueryTables.ordersDetails(primaryKey: false, autoIncrement: false)
        let key = Self.key(["id": "7", "name": "Pug", "weight": "1.1", "place": "POINT(1 2)", "created": nil, "doc": "{\"a\": 1}"])
        let result = try statements(RelationalRowChanges(updates: [key: ["name": "Pig"]]), details)
        #expect(result.count == 1)
        let note = "/* “orders” has no primary key or unique key: the row is found by every value it had, and LIMIT 1 changes only one of any rows that are "
            + "alike. */ "
        #expect(result.first?.sql == note + "UPDATE `shop`.`orders` SET `name` = ? WHERE `id` = CAST(? AS UNSIGNED) AND "
            + "`name` = CONVERT(? USING utf8mb4) COLLATE utf8mb4_0900_bin AND `weight` = CAST(? AS FLOAT) AND `created` IS NULL AND `doc` = CAST(? AS JSON) LIMIT 1")
        #expect(result.first?.parameters.map(\.value) == ["Pig", "7", "Pug", "1.1", "{\"a\": 1}"])
        let delete = try statements(RelationalRowChanges(deletes: [key]), details, literals: true)
        #expect(delete.first?.sql == note + "DELETE FROM `shop`.`orders` WHERE `id` = 7 AND `name` = CONVERT('Pug' USING utf8mb4) COLLATE utf8mb4_0900_bin AND "
            + "`weight` = CAST(1.1 AS FLOAT) AND `created` IS NULL AND `doc` = CAST('{\"a\": 1}' AS JSON) LIMIT 1")
    }

    @Test("A FLOAT key is found as the FLOAT its digits are, its new value too, and a FLOAT(M,D) key as its decimals: catches a row found by 6 of its digits, or by none")
    func floatKeys() throws {
        func details(_ type: String) -> RelationalTableDetails {
            RelationalTableDetails(object: RelationalObject(ref: MySQLQueryTables.orders, kind: .table),
                                   columns: [RelationalColumnInfo(name: "f", position: 1, type: RelationalColumnType(name: type, category: .floatingPoint),
                                                                  isNullable: false, isPrimaryKey: true),
                                             RelationalColumnInfo(name: "name", position: 2, type: MySQLQueryTypes.varchar)],
                                   constraints: [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["f"])])
        }
        let rekey = RelationalRowChanges(updates: [Self.key(["f": "1234567"]): ["f": "0.12345679"]])
        let float = try statements(rekey, details("float"))
        #expect(float.map(\.sql) == ["UPDATE `shop`.`orders` SET `f` = ? WHERE `f` = CAST(? AS FLOAT)", "SELECT * FROM `shop`.`orders` WHERE `f` = CAST(? AS FLOAT)"])
        #expect(float.map { $0.parameters.map(\.value) } == [["0.12345679", "1234567"], ["0.12345679"]])
        // The preview says the same: a number FLOAT holds as it is, another as the FLOAT it is.
        #expect(try statements(rekey, details("float"), literals: true).map(\.sql)
            == ["UPDATE `shop`.`orders` SET `f` = 0.12345679 WHERE `f` = 1234567", "SELECT * FROM `shop`.`orders` WHERE `f` = CAST(0.12345679 AS FLOAT)"])
        let inserted = try statements(RelationalRowChanges(inserts: [["f": "-1.1", "name": "x"]]), details("float unsigned"), literals: true)
        #expect(inserted.map(\.sql) == ["INSERT INTO `shop`.`orders` (`f`, `name`) VALUES (-1.1, 'x')", "SELECT * FROM `shop`.`orders` WHERE `f` = CAST(-1.1 AS FLOAT)"])
        let fixed = try statements(rekey, details("float(10,4)"))
        #expect(fixed.first?.sql == "UPDATE `shop`.`orders` SET `f` = ? WHERE CAST(`f` AS CHAR) = ?")
    }

    @Test("On servers before 8.0.17, which have no CAST to FLOAT or DOUBLE and no utf8mb4_0900_bin, numbers compare as DOUBLEs and text as its bytes: catches a table that can’t be edited there (1064, 1273)")
    func olderServers() throws {
        let old = MySQLDialect(server: MySQLQueryServers.old)
        func details(_ type: String) -> RelationalTableDetails {
            RelationalTableDetails(object: RelationalObject(ref: MySQLQueryTables.orders, kind: .table),
                                   columns: [RelationalColumnInfo(name: "n", position: 1, type: RelationalColumnType(name: type, category: .floatingPoint), isNullable: false,
                                                                  isPrimaryKey: true)],
                                   constraints: [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["n"])])
        }
        let rekey = RelationalRowChanges(updates: [Self.key(["n": "1.1"]): ["n": "2.2"]])
        let float = try old.rowChangeStatements(rekey, table: details("float"), literals: false)
        #expect(float.map(\.sql) == ["UPDATE `shop`.`orders` SET `n` = ? WHERE `n` = ? + 0e0", "SELECT * FROM `shop`.`orders` WHERE `n` = ? + 0e0"])
        #expect(float.map { $0.parameters.map(\.value) } == [["2.2", "1.100000023841858"], ["2.200000047683716"]], "the DOUBLE each FLOAT is")
        #expect(try old.rowChangeStatements(rekey, table: details("float"), literals: true).map(\.sql)
            == ["UPDATE `shop`.`orders` SET `n` = 2.2 WHERE `n` = 1.100000023841858", "SELECT * FROM `shop`.`orders` WHERE `n` = 2.200000047683716"])
        let double = try old.rowChangeStatements(rekey, table: details("double"), literals: false)
        #expect(double.map(\.sql) == float.map(\.sql) && double.map { $0.parameters.map(\.value) } == [["2.2", "1.1"], ["2.2"]])
        #expect(try dialect.rowChangeStatements(rekey, table: details("double"), literals: false).map(\.sql)
            == ["UPDATE `shop`.`orders` SET `n` = ? WHERE `n` = CAST(? AS DOUBLE)", "SELECT * FROM `shop`.`orders` WHERE `n` = CAST(? AS DOUBLE)"])

        let keyless = MySQLQueryTables.ordersDetails(primaryKey: false, autoIncrement: false)
        let key = Self.key(["name": "Pug", "weight": "1.1", "status": nil, "id": "7"])
        let delete = RelationalRowChanges(deletes: [key])
        let sent = try #require(old.rowChangeStatements(delete, table: keyless, literals: false).first)
        #expect(sent.sql.hasSuffix("DELETE FROM `shop`.`orders` WHERE `id` = CAST(? AS UNSIGNED) AND CAST(CONVERT(`name` USING utf8mb4) AS BINARY) = "
            + "CAST(CONVERT(? USING utf8mb4) AS BINARY) AND `weight` = ? + 0e0 AND `status` IS NULL LIMIT 1"), "\(sent.sql)")
        #expect(sent.parameters.map(\.value) == ["7", "Pug", "1.100000023841858"])
        let preview = try #require(old.rowChangeStatements(delete, table: keyless, literals: true).first?.sql)
        #expect(preview.contains("CAST(CONVERT(`name` USING utf8mb4) AS BINARY) = CAST(CONVERT('Pug' USING utf8mb4) AS BINARY) AND `weight` = 1.100000023841858 AND"), "\(preview)")
        // What PuggleDB doesn’t know of the server, before connecting, it takes to be a current one.
        #expect(MySQLDialect(server: nil).comparesExactly && MySQLDialect(server: MySQLQueryServers.aurora3).comparesExactly && !old.comparesExactly)
        #expect(MySQLDialect(server: MySQLServerInfo(versionString: "8.0.17")).comparesExactly)
    }

    @Test("A table without a key and a changed row with nothing comparable throws a sentence; one with something comparable writes a statement: catches a DELETE with no WHERE")
    func nothingToCompare() throws {
        let details = MySQLQueryTables.ordersDetails(primaryKey: false, autoIncrement: false)
        #expect(throws: DatabaseError.self) {
            try statements(RelationalRowChanges(deletes: [Self.key(["place": "POINT(1 2)"])]), details)
        }
        // The probe the table tab makes: every column’s value, written as literals.
        let probe = Self.key(Dictionary(details.columns.map { ($0.name, Optional("0")) }, uniquingKeysWith: { first, _ in first }))
        #expect(try !statements(RelationalRowChanges(deletes: [probe]), details, literals: true).isEmpty)
    }

    @Test("Literals read the same in every sql_mode: a quote doubled, text with a backslash as utf8mb4 hex: catches a value that means something else under NO_BACKSLASH_ESCAPES")
    func literals() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "7"]): ["name": "it's C:\\temp"]])
        let preview = try statements(changes, literals: true)[0].sql
        #expect(preview == "UPDATE `shop`.`orders` SET `name` = _utf8mb4 X'6974277320433A5C74656D70' WHERE `id` = 7")
        let quoted = try statements(RelationalRowChanges(updates: [Self.key(["id": "7"]): ["name": "it's"]]), literals: true)[0].sql
        #expect(quoted == "UPDATE `shop`.`orders` SET `name` = 'it''s' WHERE `id` = 7")
    }

    @Test("Column names match without regard to case, as MySQL’s do: catches an edit of a column the grid names in other letters that loses its conversion")
    func caseOfNames() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["ID": "7"]): ["DATA": "0x01"]])
        let update = try statements(changes)[0]
        #expect(update.sql == "UPDATE `shop`.`orders` SET `DATA` = UNHEX(?) WHERE `id` = CAST(? AS UNSIGNED)")
        #expect(update.parameters.map(\.value) == ["01", "7"])
    }
}
