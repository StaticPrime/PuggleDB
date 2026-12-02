import Foundation
import Testing
@testable import PuggleDBKit

/// The structure tab’s plans: edits combined into one ALTER TABLE with the fastest algorithm MySQL allows for all of
/// them, as checked on MySQL 8.0.46 and 8.4.13, and the older versions’ limits.
@Suite("MySQL change plans", .timeLimit(.minutes(1)))
struct MySQLChangePlanTests {
    static let orders = RelationalObjectRef(database: "shop", schema: "", name: "orders")

    /// A table like the live tests’ `t`: a key, an indexed column, text columns with their collation, a NOT NULL
    /// default, an ENUM, and an invisible timestamp with ON UPDATE.
    static func table(engine: String = "InnoDB", rowFormat: String = "Dynamic", rowVersions: Int? = 0, fullText: Bool = false) -> RelationalTableDetails {
        let text = "utf8mb4_0900_ai_ci"
        let columns = [
            RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "int", category: .integer), isNullable: false, isPrimaryKey: true),
            RelationalColumnInfo(name: "a", position: 2, type: RelationalColumnType(name: "int", category: .integer)),
            RelationalColumnInfo(name: "b", position: 3, type: RelationalColumnType(name: "varchar(10)", category: .text), collation: text),
            RelationalColumnInfo(name: "c", position: 4, type: RelationalColumnType(name: "varchar(10)", category: .text), collation: text, comment: "c"),
            RelationalColumnInfo(name: "d", position: 5, type: RelationalColumnType(name: "int", category: .integer), isNullable: false, defaultExpression: "1"),
            RelationalColumnInfo(name: "e", position: 6, type: RelationalColumnType(name: "enum('x','y')", category: .enumeration, enumLabels: ["x", "y"]),
                                 collation: text),
            RelationalColumnInfo(name: "ts", position: 7, type: RelationalColumnType(name: "timestamp(3)", category: .timestamp),
                                 defaultExpression: "CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3)", isHidden: true),
        ]
        var indexes = [RelationalIndex(name: "PRIMARY", keys: [RelationalIndexKey(column: "id")], method: "BTREE", isUnique: true, isPrimary: true),
                       RelationalIndex(name: "idx_a", keys: [RelationalIndexKey(column: "a")], method: "BTREE")]
        if fullText { indexes.append(RelationalIndex(name: "ft_c", keys: [RelationalIndexKey(column: "c")], method: "FULLTEXT")) }
        var properties = ["Engine": engine, "Row format": rowFormat]
        if let rowVersions { properties["Instant changes"] = "\(rowVersions) of 64" }
        return RelationalTableDetails(object: RelationalObject(ref: orders, kind: .table), columns: columns,
                                      constraints: [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["id"], index: "PRIMARY"),
                                                    RelationalConstraint(name: "chk_d", kind: .check, columns: [], definition: "(d > 0)"),
                                                    RelationalConstraint(name: "fk_a", kind: .foreignKey, columns: ["a"])],
                                      indexes: indexes, properties: properties)
    }

    static func plan(_ edits: [RelationalTableEdit], table: RelationalTableDetails = table(), server: MySQLServerInfo? = MySQLCatalogFake.mysql80) -> MySQLChangePlan {
        MySQLAlterPlanner.plan(edits, for: table, server: server)
    }

    static func draft(_ name: String, _ type: String, nullable: Bool = true, defaultValue: String? = nil, collation: String? = nil, comment: String? = nil)
        -> RelationalColumnDraft {
        RelationalColumnDraft(name: name, type: type, isNullable: nullable, defaultExpression: defaultValue, collation: collation, comment: comment)
    }

    // MARK: Columns

    @Test("Adding a column anywhere is instant from 8.0.29, last only from 8.0.12, and rebuilds before: catches ALGORITHM=INSTANT sent to a server that refuses it")
    func addColumn() {
        let last = Self.plan([.addColumn(Self.draft("x", "int"))])
        #expect(last.algorithm == .instant && last.lock == nil)
        #expect(last.statements == ["ALTER TABLE `shop`.`orders`\n  ADD COLUMN `x` int NULL, ALGORITHM=INSTANT"])
        let first = Self.plan([.addColumn(Self.draft("x", "int")), .moveColumn(name: "x", to: 0)])
        #expect(first.algorithm == .instant && first.statements[0].contains("ADD COLUMN `x` int NULL FIRST"))
        let older = Self.plan([.addColumn(Self.draft("x", "int")), .moveColumn(name: "x", to: 1)], server: MySQLCatalogFake.server("8.0.28"))
        #expect(older.algorithm == .inplace && older.lock == MySQLAlterLock.none && older.rebuildsTable)
        #expect(Self.plan([.addColumn(Self.draft("x", "int"))], server: MySQLCatalogFake.server("8.0.28")).algorithm == .instant)
        #expect(Self.plan([.addColumn(Self.draft("x", "int"))], server: MySQLCatalogFake.server("8.0.11")).algorithm == .inplace)
    }

    @Test("A FULLTEXT index, a COMPRESSED row format or 64 instant changes keep a column change from being instant, and FULLTEXT makes rebuilds copy: catches error 4092 and 1846 on a busy table")
    func instantLimits() {
        let fullText = Self.plan([.addColumn(Self.draft("x", "int"))], table: Self.table(fullText: true))
        #expect(fullText.algorithm == .copy && fullText.notes.contains { $0.contains("FULLTEXT index") })
        #expect(Self.plan([.addColumn(Self.draft("x", "int"))], table: Self.table(rowFormat: "Compressed")).algorithm == .inplace)
        let usedUp = Self.plan([.addColumn(Self.draft("x", "int"))], table: Self.table(rowVersions: 64))
        #expect(usedUp.algorithm == .inplace && usedUp.notes.contains { $0.contains("64 instant changes") })
        #expect(Self.plan([.renameColumn(name: "b", to: "b2")], table: Self.table(fullText: true)).algorithm == .instant)
    }

    @Test("Generated and AUTO_INCREMENT columns: a virtual one is instant, a stored one copies, a new AUTO_INCREMENT one blocks writes and gets a unique key: catches error 1075 and LOCK=NONE refused")
    func specialColumns() {
        #expect(Self.plan([.addColumn(RelationalColumnDraft(name: "g", type: "int", computedExpression: "id * 2"))]).algorithm == .instant)
        #expect(Self.plan([.addColumn(RelationalColumnDraft(name: "g", type: "int", computedExpression: "id * 2", isPersisted: true))]).algorithm == .copy)
        let counter = Self.plan([.addColumn(RelationalColumnDraft(name: "n", type: "int", isNullable: false, identity: .init()))])
        #expect(counter.algorithm == .inplace && counter.lock == .shared)
        #expect(counter.statements[0].contains("ADD UNIQUE KEY `n` (`n`)") && counter.notes.contains { $0.contains("needs a key on an AUTO_INCREMENT column") })
    }

    @Test("Dropping a column is instant from 8.0.29 unless an index uses it, which rebuilds: catches 1845 for an indexed column")
    func dropColumn() {
        #expect(Self.plan([.dropColumn(name: "d")]).algorithm == .instant)
        let indexed = Self.plan([.dropColumn(name: "a")])
        #expect(indexed.algorithm == .inplace && indexed.statements[0].contains("DROP COLUMN `a`"))
        #expect(Self.plan([.dropColumn(name: "d")], server: MySQLCatalogFake.server("8.0.28")).algorithm == .inplace)
    }

    @Test("A rename alone is RENAME COLUMN, instant from 8.0.28; with other changes it’s CHANGE COLUMN with the whole definition: catches a rename that loses the column’s type")
    func renames() {
        let rename = Self.plan([.renameColumn(name: "a", to: "a2")])
        #expect(rename.statements == ["ALTER TABLE `shop`.`orders`\n  RENAME COLUMN `a` TO `a2`, ALGORITHM=INSTANT"])
        #expect(Self.plan([.renameColumn(name: "a", to: "a2")], server: MySQLCatalogFake.server("8.0.27")).algorithm == .inplace)
        let both = Self.plan([.renameColumn(name: "c", to: "c2"), .setComment(column: "c2", text: "cee")])
        #expect(both.algorithm == .instant)
        #expect(both.statements[0].contains("CHANGE COLUMN `c` `c2` varchar(10) COLLATE utf8mb4_0900_ai_ci NULL COMMENT 'cee'"))
    }

    @Test("A comment or default change is an instant MODIFY with the whole definition, INVISIBLE and ON UPDATE kept: catches a comment edit that makes a column visible again")
    func modify() {
        let comment = Self.plan([.setComment(column: "ts", text: "touched")])
        #expect(comment.algorithm == .instant)
        #expect(comment.statements[0].contains(
            "MODIFY COLUMN `ts` timestamp(3) NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3) INVISIBLE COMMENT 'touched'"))
        let defaultValue = Self.plan([.alterColumn(name: "d", draft: Self.draft("d", "int", nullable: false, defaultValue: "5"))])
        #expect(defaultValue.algorithm == .instant && defaultValue.statements[0].contains("MODIFY COLUMN `d` int NOT NULL DEFAULT 5"))
    }

    @Test("Type changes: an ENUM label added at the end is instant, a VARCHAR lengthened within its length byte is in place, anything else copies: catches a type change sent as INPLACE")
    func typeChanges() {
        let collation = "utf8mb4_0900_ai_ci"
        #expect(Self.plan([.alterColumn(name: "e", draft: Self.draft("e", "enum('x','y','z')", collation: collation))]).algorithm == .instant)
        #expect(Self.plan([.alterColumn(name: "e", draft: Self.draft("e", "enum('y','x')", collation: collation))]).algorithm == .copy)
        #expect(Self.plan([.alterColumn(name: "b", draft: Self.draft("b", "varchar(20)", collation: collation))]).algorithm == .inplace)
        #expect(Self.plan([.alterColumn(name: "b", draft: Self.draft("b", "varchar(100)", collation: collation))]).algorithm == .copy)
        #expect(Self.plan([.alterColumn(name: "b", draft: Self.draft("b", "varchar(20)", collation: "latin1_swedish_ci"))]).algorithm == .copy)
        #expect(Self.plan([.alterColumn(name: "d", draft: Self.draft("d", "bigint", nullable: false, defaultValue: "1"))]).algorithm == .copy)
        #expect(Self.plan([.alterColumn(name: "d", draft: Self.draft("d", "INTEGER", nullable: false, defaultValue: "5"))]).algorithm == .instant)
        #expect(Self.plan([.alterColumn(name: "a", draft: Self.draft("a", "int", nullable: false))]).algorithm == .inplace)
        #expect(Self.plan([.alterColumn(name: "a", draft: RelationalColumnDraft(name: "a", type: "int", isNullable: false, identity: .init()))]).algorithm == .copy)
        #expect(MySQLAlterPlanner.isEnumAppend(from: "set('a','b','c','d','e','f','g','h')", to: "set('a','b','c','d','e','f','g','h','i')") == false)
    }

    @Test("Moving a column rebuilds in place, unless the same change adds or drops a column instantly, and only moved columns get FIRST or AFTER: catches a reorder sent as INSTANT on its own")
    func moves() throws {
        let move = Self.plan([.moveColumn(name: "c", to: 1)])
        #expect(move.algorithm == .inplace && move.statements[0].contains("MODIFY COLUMN `c` varchar(10) COLLATE utf8mb4_0900_ai_ci NULL COMMENT 'c' AFTER `id`"))
        #expect(Self.plan([.moveColumn(name: "c", to: 1), .moveColumn(name: "c", to: 3)]).statements.isEmpty)
        let withAdd = Self.plan([.addColumn(Self.draft("x", "int")), .moveColumn(name: "x", to: 1), .moveColumn(name: "c", to: 2)])
        #expect(withAdd.algorithm == .instant)
        let sql = withAdd.statements[0]
        let add = try #require(sql.range(of: "ADD COLUMN `x` int NULL AFTER `id`"))
        let modify = try #require(sql.range(of: "MODIFY COLUMN `c` varchar(10) COLLATE utf8mb4_0900_ai_ci NULL COMMENT 'c' AFTER `x`"))
        #expect(add.lowerBound < modify.lowerBound)
        #expect(Self.plan([.dropColumn(name: "d"), .moveColumn(name: "e", to: 1)]).algorithm == .instant)
    }

    // MARK: Keys, indexes and constraints

    @Test("Indexes are added in place without blocking writes, but FULLTEXT, SPATIAL and expression indexes block them: catches LOCK=NONE refused for a FULLTEXT index")
    func indexes() {
        let plain = Self.plan([.addIndex(RelationalIndexDraft(name: "idx_b", keys: [RelationalIndexKey(column: "b")]))])
        #expect(plain.algorithm == .inplace && plain.lock == MySQLAlterLock.none && plain.statements[0].contains("ADD INDEX `idx_b` (`b`)"))
        let fullText = Self.plan([.addIndex(RelationalIndexDraft(name: "ft", keys: [RelationalIndexKey(column: "c")], method: "FULLTEXT"))])
        #expect(fullText.algorithm == .inplace && fullText.lock == .shared && fullText.statements[0].contains("ADD FULLTEXT INDEX `ft` (`c`)"))
        let expression = Self.plan([.addIndex(RelationalIndexDraft(name: "fn", keys: [RelationalIndexKey(column: "abs(`a`)", isExpression: true)]))])
        #expect(expression.lock == .shared && expression.statements[0].contains("ADD INDEX `fn` ((abs(`a`)))"))
        let prefix = Self.plan([.addIndex(RelationalIndexDraft(name: "p", keys: [RelationalIndexKey(column: "`b`(4)", isExpression: true)]))])
        #expect(prefix.lock == MySQLAlterLock.none && prefix.statements[0].contains("ADD INDEX `p` (`b`(4))"))
        #expect(Self.plan([.dropIndex(name: "idx_a")]).algorithm == .inplace)
        let where_ = Self.plan([.addIndex(RelationalIndexDraft(name: "w", keys: [RelationalIndexKey(column: "a")], predicate: "a > 0"))])
        #expect(where_.statements.first?.hasPrefix("SIGNAL") == true && where_.algorithm == nil)
    }

    @Test("Keys and constraints: dropping the primary key copies unless another replaces it, foreign keys and checks copy, an unchecked foreign key goes in place with checks off, a check drop is instant: catches 1846 for an INPLACE foreign key")
    func constraints() throws {
        #expect(Self.plan([.dropConstraint(name: "PRIMARY")]).algorithm == .copy)
        let replace = Self.plan([.dropConstraint(name: "PRIMARY"), .addConstraint(RelationalConstraintDraft(kind: .primaryKey, columns: ["id", "d"]))])
        #expect(replace.algorithm == .inplace && replace.statements[0].contains("DROP PRIMARY KEY") && replace.statements[0].contains("ADD PRIMARY KEY (`id`, `d`)"))
        let target = RelationalForeignKeyTarget(table: RelationalObjectRef(database: "shop", schema: "", name: "r"), columns: ["id"])
        let checked = Self.plan([.addConstraint(RelationalConstraintDraft(name: "fk_r", kind: .foreignKey, columns: ["a"], foreignKey: target))])
        #expect(checked.algorithm == .copy && checked.statements.count == 1)
        let unchecked = Self.plan([.addConstraint(RelationalConstraintDraft(name: "fk_r", kind: .foreignKey, columns: ["a"], foreignKey: target,
                                                                            checksExistingRows: false))])
        #expect(unchecked.algorithm == .inplace && unchecked.statements.first == "SET FOREIGN_KEY_CHECKS = 0" && unchecked.statements.last == "SET FOREIGN_KEY_CHECKS = 1")
        #expect(unchecked.notes.contains { $0.contains("aren’t checked") })
        #expect(Self.plan([.addConstraint(RelationalConstraintDraft(name: "chk", kind: .check, expression: "a > 0"))]).algorithm == .copy)
        let dropCheck = Self.plan([.dropConstraint(name: "chk_d")])
        #expect(dropCheck.algorithm == .instant && dropCheck.statements[0].contains("DROP CHECK `chk_d`"))
        #expect(Self.plan([.dropConstraint(name: "fk_a")]).statements[0].contains("DROP FOREIGN KEY `fk_a`"))
        #expect(Self.plan([.addConstraint(RelationalConstraintDraft(kind: .default, columns: ["d"], expression: "9"))]).algorithm == .instant)
    }

    @Test("The table’s comment changes in place; combined edits take the slowest one’s algorithm in one ALTER, drops first: catches two ALTERs where one would do")
    func combined() throws {
        #expect(Self.plan([.setComment(column: nil, text: "x")]).algorithm == .inplace)
        let mixed = Self.plan([.addColumn(Self.draft("x", "int")), .dropColumn(name: "d"), .alterColumn(name: "b", draft: Self.draft("b", "text"))])
        #expect(mixed.algorithm == .copy && mixed.statements.count == 1 && mixed.relationalPlan.requiresRebuild && !mixed.relationalPlan.runsInTransaction)
        let sql = mixed.statements[0]
        #expect(try #require(sql.range(of: "DROP COLUMN `d`")).lowerBound < (try #require(sql.range(of: "ADD COLUMN `x`"))).lowerBound)
        #expect(Self.plan([]).statements.isEmpty)
    }

    @Test("Other engines than InnoDB copy for anything but renames, defaults and comments: catches ALGORITHM=INPLACE sent for a MyISAM table")
    func otherEngines() {
        let myISAM = Self.table(engine: "MyISAM")
        let add = Self.plan([.addColumn(Self.draft("x", "int"))], table: myISAM)
        #expect(add.algorithm == .copy && add.notes.contains { $0.contains("MyISAM") })
        #expect(Self.plan([.renameColumn(name: "a", to: "a2")], table: myISAM).algorithm == .instant)
        #expect(Self.plan([.setComment(column: nil, text: "x")], table: myISAM).algorithm == .instant)
        #expect(Self.plan([.addIndex(RelationalIndexDraft(name: "i", keys: [RelationalIndexKey(column: "b")]))], table: myISAM).algorithm == .copy)
    }

    @Test("A view’s columns can’t be changed with ALTER TABLE, and a column that’s gone is refused: catches an ALTER TABLE sent for a view")
    func refusals() {
        var view = Self.table()
        view.object.kind = .view
        #expect(Self.plan([.addColumn(Self.draft("x", "int"))], table: view).statements.first?.contains("CREATE OR REPLACE VIEW") == true)
        let gone = Self.plan([.alterColumn(name: "nope", draft: Self.draft("nope", "int"))])
        #expect(gone.statements.first?.hasPrefix("SIGNAL") == true)
    }

    // MARK: Table options

    @Test("Table options: the comment and next AUTO_INCREMENT change in place, a new engine or converted character set copies, a default character set doesn’t: catches CONVERT TO for a default change")
    func options() {
        let details = MySQLTableDetails(details: Self.table())
        let old = MySQLTableOptions(engine: "InnoDB", rowFormat: "DYNAMIC", characterSet: "utf8mb4", collation: "utf8mb4_0900_ai_ci", comment: "", autoIncrement: 10)
        var new = old
        new.comment = "it's"
        new.autoIncrement = 500
        let simple = MySQLScripting.optionsPlan(from: old, to: new, for: details, server: MySQLCatalogFake.mysql80)
        #expect(simple.algorithm == .inplace && simple.statements == ["ALTER TABLE `shop`.`orders` COMMENT = 'it''s', AUTO_INCREMENT = 500, ALGORITHM=INPLACE, LOCK=NONE"])
        var engine = old
        engine.engine = "MyISAM"
        #expect(MySQLScripting.optionsPlan(from: old, to: engine, for: details, server: nil).algorithm == .copy)
        var charset = old
        charset.characterSet = "latin1"
        charset.collation = "latin1_swedish_ci"
        let defaultOnly = MySQLScripting.optionsPlan(from: old, to: charset, for: details, server: nil)
        #expect(defaultOnly.algorithm == .inplace && defaultOnly.statements[0].contains("DEFAULT CHARACTER SET latin1 COLLATE latin1_swedish_ci"))
        let converted = MySQLScripting.optionsPlan(from: old, to: charset, for: details, convertsColumns: true, server: nil)
        #expect(converted.algorithm == .copy && converted.statements[0].contains("CONVERT TO CHARACTER SET latin1"))
        var rowFormat = old
        rowFormat.rowFormat = "COMPACT"
        #expect(MySQLScripting.optionsPlan(from: old, to: rowFormat, for: MySQLTableDetails(details: Self.table(fullText: true)), server: nil).algorithm == .copy)
        #expect(MySQLScripting.optionsPlan(from: old, to: old, for: details, server: nil).statements.isEmpty)
    }
}
