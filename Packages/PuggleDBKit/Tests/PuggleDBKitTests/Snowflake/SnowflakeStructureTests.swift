import Foundation
import Testing
@testable import PuggleDBKit

/// Snowflake's structure changes: the DDL each form writes, and the planner's choice between ALTER TABLE in place and a
/// rebuild that swaps a new table in.
@Suite("Snowflake structure")
struct SnowflakeStructureTests {
    let dialect = SnowflakeDialect()
    let orders = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")
    let tax = RelationalRoutine(database: "SHOP", schema: "PUBLIC", name: "TAX", kind: .function, arguments: "AMOUNT NUMBER(10,2), REGION VARCHAR")

    @Test("CREATE TABLE and ADD COLUMN write each column's type, collation, default or identity, NOT NULL and comment")
    func columns() {
        let columns = [
            RelationalColumnDraft(name: "ID", type: "NUMBER(38,0)", isNullable: false, identity: .init(seed: "1", increment: "1")),
            RelationalColumnDraft(name: "note", type: "VARCHAR(100)", defaultExpression: "'none'", collation: "en-ci", comment: "it's"),
            RelationalColumnDraft(name: "CREATED", type: "TIMESTAMP_NTZ", defaultExpression: "CURRENT_TIMESTAMP()"),
        ]
        #expect(dialect.createTable(orders, columns: columns, comment: "Orders") == ["""
            CREATE TABLE SHOP.PUBLIC.ORDERS (
              ID NUMBER(38,0) AUTOINCREMENT START 1 INCREMENT 1 NOT NULL,
              "note" VARCHAR(100) COLLATE 'en-ci' DEFAULT 'none' COMMENT 'it''s',
              CREATED TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
            ) COMMENT = 'Orders'
            """])
        #expect(dialect.addColumn(RelationalColumnDraft(name: "QTY", type: "NUMBER(10,0)", isNullable: false, defaultExpression: "0"), to: orders)
            == ["ALTER TABLE SHOP.PUBLIC.ORDERS ADD COLUMN QTY NUMBER(10,0) DEFAULT 0 NOT NULL"])
        #expect(dialect.dropColumn("note", from: orders, cascade: true) == ["ALTER TABLE SHOP.PUBLIC.ORDERS DROP COLUMN \"note\""])
        #expect(dialect.createIndex(RelationalIndexDraft(name: "BY_NOTE", keys: [RelationalIndexKey(column: "note")], includedColumns: ["ID"]), on: orders)
            == ["CREATE INDEX BY_NOTE ON SHOP.PUBLIC.ORDERS (\"note\") INCLUDE (ID)"])
        let options = dialect.ddlOptions
        #expect(options.columnTypes.contains("NUMBER(38,0)") && options.dropsCascade && options.indexMethods.isEmpty && options.maxIdentifierLength == 255)
    }

    @Test("Constraints, drops, renames, truncates, comments, schemas and databases in Snowflake's words")
    func statements() {
        let customers = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CUSTOMERS")
        #expect(dialect.addConstraint(RelationalConstraintDraft(name: "PK", kind: .primaryKey, columns: ["ID"]), to: orders)
            == ["ALTER TABLE SHOP.PUBLIC.ORDERS ADD CONSTRAINT PK PRIMARY KEY (ID)"])
        #expect(dialect.addConstraint(RelationalConstraintDraft(kind: .foreignKey, columns: ["CUSTOMER"], foreignKey: RelationalForeignKeyTarget(table: customers, columns: ["ID"]),
                                                                onDelete: .cascade), to: orders)
            == ["ALTER TABLE SHOP.PUBLIC.ORDERS ADD FOREIGN KEY (CUSTOMER) REFERENCES SHOP.PUBLIC.CUSTOMERS (ID) ON DELETE CASCADE"])
        #expect(dialect.addConstraint(RelationalConstraintDraft(kind: .check, columns: ["ID"], expression: "ID > 0"), to: orders).isEmpty)
        #expect(dialect.addConstraint(RelationalConstraintDraft(kind: .notNull, columns: ["note"]), to: orders)
            == ["ALTER TABLE SHOP.PUBLIC.ORDERS ALTER COLUMN \"note\" SET NOT NULL"])

        let view = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "V")
        let drops: [(RelationalDropTarget, Bool, [String])] = [
            (.object(orders, .table), false, ["DROP TABLE SHOP.PUBLIC.ORDERS"]),
            (.object(orders, .table), true, ["DROP TABLE SHOP.PUBLIC.ORDERS CASCADE"]),
            (.object(view, .view), true, ["DROP VIEW SHOP.PUBLIC.V"]),
            (.object(view, .materializedView), false, ["DROP MATERIALIZED VIEW SHOP.PUBLIC.V"]),
            (.routine(tax), false, ["DROP FUNCTION SHOP.PUBLIC.TAX(NUMBER(10,2), VARCHAR)"]),
            (.index(orders, "BY_NOTE"), false, ["DROP INDEX SHOP.PUBLIC.ORDERS.BY_NOTE"]),
            (.constraint(orders, "PK"), false, ["ALTER TABLE SHOP.PUBLIC.ORDERS DROP CONSTRAINT PK"]),
            (.trigger(orders, "T"), false, []),
            (.schema(database: "SHOP", name: "STAGING"), true, ["DROP SCHEMA SHOP.STAGING CASCADE"]),
            (.database("SHOP"), false, ["DROP DATABASE SHOP"]),
            (.other(kind: "stage", database: "SHOP", schema: "PUBLIC", name: "LANDING", parent: nil), true, ["DROP STAGE SHOP.PUBLIC.LANDING"]),
            (.other(kind: "file format", database: "SHOP", schema: "PUBLIC", name: "csv", parent: nil), false, ["DROP FILE FORMAT SHOP.PUBLIC.\"csv\""]),
            (.other(kind: "dynamic table", database: "SHOP", schema: "PUBLIC", name: "DT", parent: nil), true, ["DROP DYNAMIC TABLE SHOP.PUBLIC.DT CASCADE"]),
            (.other(kind: "warehouse", database: nil, schema: nil, name: "COMPUTE_WH", parent: nil), false, ["DROP WAREHOUSE COMPUTE_WH"]),
            (.other(kind: "column", database: nil, schema: nil, name: "note", parent: orders), false, ["ALTER TABLE SHOP.PUBLIC.ORDERS DROP COLUMN \"note\""]),
        ]
        for (target, cascade, expected) in drops { #expect(dialect.drop(target, cascade: cascade) == expected, "\(target)") }

        #expect(dialect.rename(orders, kind: .table, to: "SALES") == ["ALTER TABLE SHOP.PUBLIC.ORDERS RENAME TO SHOP.PUBLIC.SALES"])
        #expect(dialect.rename(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "IDS"), kind: .sequence, to: "ids")
            == ["ALTER SEQUENCE SHOP.PUBLIC.IDS RENAME TO SHOP.PUBLIC.\"ids\""])
        #expect(dialect.rename(orders, kind: .externalTable, to: "X").isEmpty)
        #expect(dialect.truncate([orders, customers], options: []) == ["TRUNCATE TABLE SHOP.PUBLIC.ORDERS", "TRUNCATE TABLE SHOP.PUBLIC.CUSTOMERS"])

        let column = RelationalDefinitionTarget.other(kind: "column", database: nil, schema: nil, name: "note", parent: orders)
        let comments: [(String, RelationalDefinitionTarget, [String])] = [
            ("Orders", .object(orders, .table), ["COMMENT ON TABLE SHOP.PUBLIC.ORDERS IS 'Orders'"]),
            ("", .object(view, .view), ["ALTER VIEW SHOP.PUBLIC.V UNSET COMMENT"]),
            ("x", .routine(tax), ["ALTER FUNCTION SHOP.PUBLIC.TAX(NUMBER(10,2), VARCHAR) SET COMMENT = 'x'"]),
            ("x", .schema(database: "SHOP", name: "PUBLIC"), ["COMMENT ON SCHEMA SHOP.PUBLIC IS 'x'"]),
            ("it's", column, ["COMMENT ON COLUMN SHOP.PUBLIC.ORDERS.\"note\" IS 'it''s'"]),
            ("", column, ["ALTER TABLE SHOP.PUBLIC.ORDERS ALTER COLUMN \"note\" UNSET COMMENT"]),
            ("w", .other(kind: "warehouse", database: nil, schema: nil, name: "COMPUTE_WH", parent: nil), ["COMMENT ON WAREHOUSE COMPUTE_WH IS 'w'"]),
        ]
        for (text, target, expected) in comments { #expect(dialect.setComment(text, on: target) == expected, "\(target)") }

        #expect(dialect.createSchema("STAGING", owner: "") == ["CREATE SCHEMA STAGING"])
        #expect(dialect.createSchema("STAGING", owner: "ETL") == ["CREATE SCHEMA STAGING", "GRANT OWNERSHIP ON SCHEMA STAGING TO ROLE ETL COPY CURRENT GRANTS"])
        #expect(dialect.createDatabase("scratch", options: ["TRANSIENT": "true", "DATA_RETENTION_TIME_IN_DAYS": "0", "COMMENT": "tmp"])
            == ["CREATE TRANSIENT DATABASE \"scratch\" DATA_RETENTION_TIME_IN_DAYS = 0 COMMENT = 'tmp'"])
        #expect(dialect.createDatabase("SHOP", options: [:]) == ["CREATE DATABASE SHOP"])
    }

    func details(kind: RelationalObjectKind = .table, properties: [String: String] = ["Kind": "Transient", "Clustering Key": "LINEAR(CREATED)",
                                                                                         "Data Retention (Days)": "1", "Change Tracking": "ON"])
        -> RelationalTableDetails {
        let type = SnowflakeColumnTypes.columnType
        return RelationalTableDetails(
            object: RelationalObject(ref: orders, kind: kind, owner: "SYSADMIN", comment: "Orders"),
            columns: [RelationalColumnInfo(name: "ID", position: 1, type: type("NUMBER(38,0)"), isNullable: false),
                      RelationalColumnInfo(name: "NOTE", position: 2, type: type("VARCHAR(100)")),
                      RelationalColumnInfo(name: "QTY", position: 3, type: type("NUMBER(10,0)"), defaultExpression: "0"),
                      RelationalColumnInfo(name: "PRICE", position: 4, type: type("NUMBER(10,2)")),
                      RelationalColumnInfo(name: "CREATED", position: 5, type: type("TIMESTAMP_NTZ(9)"))],
            constraints: [RelationalConstraint(name: "PK", kind: .primaryKey, columns: ["ID"])],
            properties: properties)
    }

    @Test("Changes Snowflake makes in place: one ALTER after another, none in a transaction")
    func inPlace() {
        let plan = dialect.plan([
            .addColumn(RelationalColumnDraft(name: "REGION", type: "VARCHAR(10)")),
            .renameColumn(name: "NOTE", to: "MEMO"),
            .alterColumn(name: "MEMO", draft: RelationalColumnDraft(name: "MEMO", type: "VARCHAR(200)", isNullable: false, comment: "why")),
            .alterColumn(name: "QTY", draft: RelationalColumnDraft(name: "QTY", type: "NUMBER(12,0)")),
            .alterColumn(name: "PRICE", draft: RelationalColumnDraft(name: "PRICE", type: "DECIMAL(10, 2)")),
            .addConstraint(RelationalConstraintDraft(name: "UQ", kind: .unique, columns: ["MEMO"])),
            .dropConstraint(name: "PK"),
            .setComment(column: nil, text: "Orders"),
            .setComment(column: "REGION", text: ""),
        ], for: details())
        let table = "ALTER TABLE SHOP.PUBLIC.ORDERS"
        #expect(plan.statements == [
            table + " ADD COLUMN REGION VARCHAR(10)", table + " RENAME COLUMN NOTE TO MEMO", table + " ALTER COLUMN MEMO SET DATA TYPE VARCHAR(200)",
            table + " ALTER COLUMN MEMO SET NOT NULL", table + " ALTER COLUMN MEMO COMMENT 'why'", table + " ALTER COLUMN QTY SET DATA TYPE NUMBER(12,0)",
            table + " ALTER COLUMN QTY DROP DEFAULT", table + " ADD CONSTRAINT UQ UNIQUE (MEMO)", table + " DROP CONSTRAINT PK",
            table + " SET COMMENT = 'Orders'", table + " ALTER COLUMN REGION UNSET COMMENT",
        ])
        #expect(!plan.requiresRebuild && !plan.runsInTransaction && plan.notes.isEmpty)
        let sequence = dialect.plan([.alterColumn(name: "QTY", draft: RelationalColumnDraft(name: "QTY", type: "NUMBER(10,0)", defaultExpression: "SHOP.PUBLIC.IDS.NEXTVAL"))],
                                    for: details())
        #expect(sequence.statements == [table + " ALTER COLUMN QTY SET DEFAULT SHOP.PUBLIC.IDS.NEXTVAL"])
        let info = details().columns[1]
        #expect(dialect.alterColumn(info, to: RelationalColumnDraft(name: "NOTE", type: "STRING"), in: details())
            == [table + " ALTER COLUMN NOTE SET DATA TYPE STRING"])
        #expect(dialect.plan([], for: details()).statements.isEmpty)
    }

    @Test("Other changes rebuild the table: a copy with the old grants, the rows copied in, swapped in, the old one dropped")
    func rebuild() throws {
        let plan = dialect.plan([
            .alterColumn(name: "QTY", draft: RelationalColumnDraft(name: "QTY", type: "VARCHAR(20)")),
            .moveColumn(name: "PRICE", to: 1),
            .dropColumn(name: "NOTE"),
        ], for: details())
        let copy = "SHOP.PUBLIC.PUGGLEDB_REBUILD_ORDERS"
        #expect(plan.statements == [
            "CREATE OR REPLACE TRANSIENT TABLE \(copy) LIKE SHOP.PUBLIC.ORDERS COPY GRANTS",
            "CREATE OR REPLACE TRANSIENT TABLE \(copy) (\n  ID NUMBER(38,0) NOT NULL,\n  PRICE NUMBER(10,2),\n  QTY VARCHAR(20),\n  CREATED TIMESTAMP_NTZ(9),\n"
                + "  CONSTRAINT PK PRIMARY KEY (ID)\n) CLUSTER BY (CREATED) DATA_RETENTION_TIME_IN_DAYS = 1 CHANGE_TRACKING = TRUE COPY GRANTS COMMENT = 'Orders'",
            "INSERT INTO \(copy) (ID, PRICE, QTY, CREATED) SELECT ID, PRICE, CAST(QTY AS VARCHAR(20)), CREATED FROM SHOP.PUBLIC.ORDERS",
            "ALTER TABLE SHOP.PUBLIC.ORDERS SWAP WITH \(copy)",
            "DROP TABLE \(copy)",
        ])
        #expect(plan.requiresRebuild && !plan.runsInTransaction && plan.notes.count == 4 && plan.notes[1].contains("SYSADMIN"))

        let identity = dialect.plan([.alterColumn(name: "ID", draft: RelationalColumnDraft(name: "ID", type: "NUMBER(38,0)", isNullable: false,
                                                                                            identity: .init(seed: "100", increment: "1")))], for: details(properties: [:]))
        #expect(identity.requiresRebuild && identity.statements[1].contains("ID NUMBER(38,0) AUTOINCREMENT START 100 INCREMENT 1 NOT NULL"))
        #expect(identity.statements[0] == "CREATE OR REPLACE TABLE \(copy) LIKE SHOP.PUBLIC.ORDERS COPY GRANTS")
        #expect(identity.notes.contains { $0.hasPrefix("Identity columns keep their values") })
        let renamedKey = dialect.plan([.renameColumn(name: "ID", to: "ORDER_ID"), .moveColumn(name: "ORDER_ID", to: 4)], for: details(properties: [:]))
        #expect(renamedKey.statements[1].contains("CONSTRAINT PK PRIMARY KEY (ORDER_ID)") && renamedKey.statements[2].contains("(NOTE, QTY, PRICE, CREATED, ORDER_ID) SELECT NOTE, QTY, PRICE, CREATED, ID FROM"))
        let otherDefault = dialect.plan([.alterColumn(name: "QTY", draft: RelationalColumnDraft(name: "QTY", type: "NUMBER(10,0)", defaultExpression: "1"))], for: details())
        #expect(otherDefault.requiresRebuild)
    }

    @Test("What can't be planned is refused in a sentence")
    func refusals() {
        func refusal(_ edits: [RelationalTableEdit], _ details: RelationalTableDetails) -> String? {
            let plan = dialect.plan(edits, for: details)
            return plan.statements.isEmpty ? plan.notes.first : nil
        }
        let move: [RelationalTableEdit] = [.moveColumn(name: "QTY", to: 0)]
        #expect(refusal(move, details(kind: .view))?.hasPrefix("“ORDERS” is a view") == true)
        #expect(refusal(move, details(properties: ["Kind": "Dynamic"]))?.hasPrefix("“ORDERS” is a dynamic table") == true)
        #expect(refusal(move, details(properties: ["Kind": "Hybrid"]))?.contains("a hybrid table can’t be swapped") == true)
        #expect(refusal([.addConstraint(RelationalConstraintDraft(kind: .check, columns: ["QTY"], expression: "QTY > 0"))], details())
            == "Snowflake has no CHECK constraints, so this one can’t be added.")
        #expect(refusal([.addIndex(RelationalIndexDraft(name: "I", keys: [RelationalIndexKey(column: "QTY")]))], details())?.hasPrefix("Only hybrid tables") == true)
        #expect(dialect.plan([.addIndex(RelationalIndexDraft(name: "I", keys: [RelationalIndexKey(column: "QTY")]))], for: details(properties: ["Kind": "Hybrid"]))
            .statements == ["CREATE INDEX I ON SHOP.PUBLIC.ORDERS (QTY)"])
        #expect(refusal([.alterColumn(name: "NOPE", draft: RelationalColumnDraft(name: "NOPE", type: "INT"))], details()) == "The table has no column “NOPE”.")
    }
}
