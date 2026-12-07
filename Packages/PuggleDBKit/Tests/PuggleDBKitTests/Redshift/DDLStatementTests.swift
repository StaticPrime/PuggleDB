import Foundation
import Testing
@testable import PuggleDBKit

/// The structure statements Redshift's dialect writes for the shared code: tables, columns, drops, renames, TRUNCATE,
/// comments, schemas with their quotas and databases with their options.
@Suite("Redshift DDL statements")
struct RedshiftDDLStatementTests {
    let dialect = RedshiftDialect()
    let orders = RelationalObjectRef(database: "dev", schema: "sales", name: "orders")

    @Test("CREATE TABLE with Redshift's folded names and AUTO layout, then comments; a column added with its comment")
    func tables() {
        #expect(dialect.createTable(RelationalObjectRef(database: "dev", schema: "sales", name: "New Orders"), columns: [
            RelationalColumnDraft(name: "ID", type: "bigint", isNullable: false, identity: RelationalColumnDraft.Identity(seed: "1", increment: "1", isAlways: true)),
            RelationalColumnDraft(name: "Note", type: "varchar(100)", defaultExpression: "'none'", collation: "ci", comment: "It's free text"),
            RelationalColumnDraft(name: "placed", type: ""),
        ], comment: "Orders \\ new") == [
            "CREATE TABLE sales.\"new orders\" (\n  id bigint IDENTITY(1, 1) NOT NULL,\n  note varchar(100) DEFAULT 'none' COLLATE CASE_INSENSITIVE,\n  placed varchar(256)\n)",
            "COMMENT ON TABLE sales.\"new orders\" IS 'Orders \\\\ new'",
            "COMMENT ON COLUMN sales.\"new orders\".note IS 'It''s free text'",
        ])
        let caseSensitive = RedshiftDialect(isCaseSensitiveIdentifier: true)
        #expect(caseSensitive.createTable(RelationalObjectRef(database: "dev", schema: "sales", name: "Orders"),
                                          columns: [RelationalColumnDraft(name: "Id", type: "int")], comment: "")
            == ["CREATE TABLE sales.\"Orders\" (\n  \"Id\" int\n)"])
        #expect(dialect.addColumn(RelationalColumnDraft(name: "Total", type: "decimal(12,2)", isNullable: false, defaultExpression: "0", comment: "Sum"), to: orders) == [
            "ALTER TABLE sales.orders ADD COLUMN total decimal(12,2) DEFAULT 0 NOT NULL",
            "COMMENT ON COLUMN sales.orders.total IS 'Sum'",
        ])
        #expect(dialect.dropColumn("region", from: orders, cascade: true) == ["ALTER TABLE sales.orders DROP COLUMN region CASCADE"])
        #expect(dialect.createIndex(RelationalIndexDraft(name: "i", keys: [RelationalIndexKey(column: "region")]), on: orders).isEmpty)
        #expect(dialect.addConstraint(RelationalConstraintDraft(name: "Orders_PK", kind: .primaryKey, columns: ["id"]), to: orders)
            == ["ALTER TABLE sales.orders ADD CONSTRAINT orders_pk PRIMARY KEY (id)"])
        #expect(dialect.addConstraint(RelationalConstraintDraft(kind: .check, columns: ["id"], expression: "id > 0"), to: orders).isEmpty)
        #expect(dialect.ddlOptions.indexMethods.isEmpty && dialect.ddlOptions.dropsCascade && dialect.ddlOptions.maxIdentifierLength == 127)
    }

    @Test("DROP, RENAME and TRUNCATE in each kind's words; TRUNCATE a table to a statement")
    func dropsAndRenames() {
        let spectrum = RelationalObjectRef(database: "dev", schema: "spectrum", name: "clicks")
        #expect(dialect.drop(.object(orders, .table), cascade: false) == ["DROP TABLE sales.orders"])
        #expect(dialect.drop(.object(orders, .view), cascade: true) == ["DROP VIEW sales.orders CASCADE"])
        #expect(dialect.drop(.object(orders, .materializedView), cascade: false) == ["DROP MATERIALIZED VIEW sales.orders"])
        #expect(dialect.drop(.object(spectrum, .externalTable), cascade: true) == ["DROP TABLE spectrum.clicks"])
        let tax = RelationalRoutine(database: "dev", schema: "sales", name: "tax", kind: .function, arguments: "numeric, varchar")
        let refresh = RelationalRoutine(database: "dev", schema: "sales", name: "Refresh", kind: .procedure, arguments: "days integer")
        #expect(dialect.drop(.routine(tax), cascade: true) == ["DROP FUNCTION sales.tax(numeric, varchar) CASCADE"])
        #expect(dialect.drop(.routine(refresh), cascade: true) == ["DROP PROCEDURE sales.\"Refresh\"(days integer)"])
        #expect(dialect.drop(.constraint(orders, "orders_pkey"), cascade: false) == ["ALTER TABLE sales.orders DROP CONSTRAINT orders_pkey"])
        #expect(dialect.drop(.schema(database: "dev", name: "sales"), cascade: true) == ["DROP SCHEMA sales CASCADE"])
        #expect(dialect.drop(.database("shop"), cascade: false) == ["DROP DATABASE shop"])
        #expect(dialect.drop(.other(kind: "column", database: "dev", schema: "sales", name: "region", parent: orders), cascade: false)
            == ["ALTER TABLE sales.orders DROP COLUMN region"])
        #expect(dialect.drop(.other(kind: "datashare", database: "dev", schema: nil, name: "Sales Share", parent: nil), cascade: false)
            == ["DROP DATASHARE \"Sales Share\""])
        #expect(dialect.drop(.index(orders, "i"), cascade: false).isEmpty)

        #expect(dialect.rename(orders, kind: .table, to: "Orders_2024") == ["ALTER TABLE sales.orders RENAME TO orders_2024"])
        #expect(dialect.rename(orders, kind: .view, to: "recent") == ["ALTER TABLE sales.orders RENAME TO recent"])
        #expect(dialect.rename(orders, kind: .materializedView, to: "recent").isEmpty)
        #expect(dialect.truncate([orders, spectrum], options: []) == ["TRUNCATE sales.orders", "TRUNCATE spectrum.clicks"])
        #expect(dialect.truncate([orders], options: []).allSatisfy(RedshiftDDLTransactions.commitsOnItsOwn))
    }

    @Test("COMMENT ON tables, views, columns, constraints, schemas and databases, with IS NULL to remove one")
    func comments() {
        #expect(dialect.setComment("Every order", on: .object(orders, .table)) == ["COMMENT ON TABLE sales.orders IS 'Every order'"])
        #expect(dialect.setComment("", on: .object(orders, .materializedView)) == ["COMMENT ON VIEW sales.orders IS NULL"])
        #expect(dialect.setComment("Where", on: .other(kind: "column", database: "dev", schema: "sales", name: "region", parent: orders))
            == ["COMMENT ON COLUMN sales.orders.region IS 'Where'"])
        #expect(dialect.setComment("Key", on: .other(kind: "constraint", database: "dev", schema: "sales", name: "orders_pkey", parent: orders))
            == ["COMMENT ON CONSTRAINT orders_pkey ON sales.orders IS 'Key'"])
        #expect(dialect.setComment("Shop's", on: .schema(database: "dev", name: "sales")) == ["COMMENT ON SCHEMA sales IS 'Shop''s'"])
        #expect(dialect.setComment("Main", on: .other(kind: "database", database: "dev", schema: nil, name: "dev", parent: nil))
            == ["COMMENT ON DATABASE dev IS 'Main'"])
        #expect(dialect.setComment("x", on: .routine(RelationalRoutine(database: "dev", schema: "sales", name: "tax"))).isEmpty)
    }

    @Test("Schemas with an owner and a quota, and databases with their options, alone outside a transaction")
    func schemasAndDatabases() {
        #expect(dialect.createSchema("Sales", owner: "Ann") == ["CREATE SCHEMA sales AUTHORIZATION ann"])
        #expect(dialect.createSchema("sales", owner: "") == ["CREATE SCHEMA sales"])
        #expect(RedshiftSchemaDDL.create("sales", owner: "ann", quota: .megabytes(50 * 1024), ifNotExists: true)
            == "CREATE SCHEMA IF NOT EXISTS sales AUTHORIZATION ann QUOTA 50 GB")
        #expect(RedshiftSchemaDDL.quota(.unlimited, on: "sales") == "ALTER SCHEMA sales QUOTA UNLIMITED")
        #expect(RedshiftSchemaDDL.quota(.megabytes(2 * 1024 * 1024), on: "sales") == "ALTER SCHEMA sales QUOTA 2 TB")
        #expect(RedshiftSchemaDDL.quota(.megabytes(1500), on: "Sales") == "ALTER SCHEMA \"Sales\" QUOTA 1500 MB")
        #expect(RedshiftSchemaDDL.owner("Bob", of: "sales") == "ALTER SCHEMA sales OWNER TO bob")
        #expect(RedshiftSchemaDDL.rename("sales", to: "Shop") == "ALTER SCHEMA sales RENAME TO shop")
        #expect(RedshiftSchemaDDL.Quota("50 gb") == .megabytes(51_200) && RedshiftSchemaDDL.Quota("2TB") == .megabytes(2_097_152))
        #expect(RedshiftSchemaDDL.Quota("512") == .megabytes(512) && RedshiftSchemaDDL.Quota("unlimited") == .unlimited)
        #expect(RedshiftSchemaDDL.Quota("-1") == .unlimited && RedshiftSchemaDDL.Quota("lots") == nil && RedshiftSchemaDDL.Quota("5 PB") == nil)

        let created = dialect.createDatabase("Shop", options: [
            RedshiftSchemaDDL.DatabaseOption.owner: "Ann", RedshiftSchemaDDL.DatabaseOption.connectionLimit: "25",
            RedshiftSchemaDDL.DatabaseOption.collation: "ci", RedshiftSchemaDDL.DatabaseOption.isolationLevel: "snapshot", "TABLESPACE": "fast",
        ])
        #expect(created == ["CREATE DATABASE shop OWNER ann CONNECTION LIMIT 25 COLLATE CASE_INSENSITIVE ISOLATION LEVEL SNAPSHOT"])
        #expect(dialect.createDatabase("shop", options: ["connection limit": "unlimited", "ISOLATION LEVEL": "READ COMMITTED"])
            == ["CREATE DATABASE shop CONNECTION LIMIT UNLIMITED"])
        #expect(created.allSatisfy(RedshiftDDLTransactions.runsAlone))
        #expect(RedshiftDDLTransactions.runsAlone(RedshiftSchemaDDL.dropDatabase("shop")))
    }
}
