import Foundation
import Testing
@testable import PuggleDBKit

/// A table tab's row changes against the local Redshift stand-in, through the Kit's own connector: a row found by its
/// declared key with the one-row check, a key two rows share refused by it, and a row of a table without a key found by
/// every value it had.
///
/// Live suites run only through `rs-run.sh`, which starts the stand-in: from `Packages/PuggleDBKit`,
/// `../../../rs-run.sh -- ../../../slot.sh swift test -j 4 --skip-build --scratch-path ../../../.build-rs-query --filter RedshiftQueryLiveTests`.
@Suite("Live: Redshift queries", .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(3)))
struct RedshiftQueryLiveTests {
    // MARK: Row changes

    @Test("A row found by its declared key changes alone and is read back by the key; a change to a key two rows share reaches both, so the one-row check rolls it back and both stay as they were")
    func keyedChanges() async throws {
        try await Self.withConnection { connection, dialect in
            let ref = Self.newTable("keyed")
            let table = dialect.qualifiedName(ref)
            _ = try await connection.execute("CREATE TABLE \(table) (id integer NOT NULL, name varchar(20), qty integer, PRIMARY KEY (id))")
            try await Self.dropping(table, on: connection) {
                _ = try await connection.execute("INSERT INTO \(table) VALUES (1, 'one', 1), (2, 'two', 2), (2, 'two again', 3)")
                let details = RelationalTableDetails(object: RelationalObject(ref: ref, kind: .table), columns: [
                    Self.column("id", 1, "integer", .integer, nullable: false), Self.column("name", 2, "character varying(20)", .text),
                    Self.column("qty", 3, "integer", .integer),
                ], constraints: [RelationalConstraint(name: ref.name + "_pkey", kind: .primaryKey, columns: ["id"])])

                let one = try dialect.rowChangeStatements(RelationalRowChanges(updates: [Self.key(["id": "1"]): Self.values(["name": "uno"])]), table: details,
                                                          literals: false)
                #expect(one.map(\.sql) == ["UPDATE \(table) SET name = $1 WHERE id = $2", "SELECT * FROM \(table) WHERE id = $1"])
                let changed = try await Self.submit(one, on: connection)
                #expect(changed.committed && changed.counts == [1, 1])
                #expect(changed.results.last?.first?.rows == [["1", "uno", "1"]])

                let shared = try dialect.rowChangeStatements(RelationalRowChanges(updates: [Self.key(["id": "2"]): Self.values(["name": "deux"])]),
                                                             table: details, literals: false)
                let refused = try await Self.submit(shared, on: connection)
                #expect(!refused.committed && refused.counts == [2])
                let twos = try await connection.query("SELECT name FROM \(table) WHERE id = 2 ORDER BY qty").rows
                #expect(twos == [["two"], ["two again"]])
                let status = await connection.transactionStatus
                #expect(status == .idle)
            }
        }
    }

    @Test("A row of a table without a key whose columns all compare exactly is found by every value the server sent for it, as text: integers, a decimal, a boolean, padded and varying characters, a date, a time, timestamps with and without a time zone, and a NULL")
    func everyValue() async throws {
        try await Self.withConnection { connection, dialect in
            let ref = Self.newTable("plain")
            let table = dialect.qualifiedName(ref)
            _ = try await connection.execute("""
                CREATE TABLE \(table) (n integer, big bigint, amount numeric(10,2), flag boolean, code char(4), label varchar(20), day date, \
                at_time time, at timestamp, at_zone timestamptz, note varchar(10))
                """)
            try await Self.dropping(table, on: connection) {
                // Two rows that differ only in their time: only every value together finds one.
                _ = try await connection.execute("""
                    INSERT INTO \(table) VALUES \
                    (7, 9000000000, 12.50, true, 'ab', 'Pug', '2026-03-01', '10:00:00', '2026-03-01 10:00:00', '2026-03-01 10:00:00+00', NULL), \
                    (7, 9000000000, 12.50, true, 'ab', 'Pug', '2026-03-01', '10:00:01', '2026-03-01 10:00:00', '2026-03-01 10:00:00+00', NULL)
                    """)
                let read = try await connection.query("SELECT * FROM \(table) WHERE at_time = '10:00:00'")
                let row = try #require(read.rows.first)
                let details = RelationalTableDetails(object: RelationalObject(ref: ref, kind: .table), columns: read.columns.enumerated().map { index, column in
                    RelationalColumnInfo(name: column.name, position: index + 1, type: column.type)
                })
                #expect(RedshiftRowFinding(details) == .everyValue, "\(read.columns.map(\.type.name))")

                let found = Self.rowKey(read.columns, row)
                let update = try dialect.rowChangeStatements(RelationalRowChanges(updates: [found: Self.values(["label": "Puggle"])]), table: details,
                                                             literals: false)
                let changed = try await Self.submit(update, on: connection)
                #expect(changed.committed && changed.counts == [1], "\(update.map(\.sql)) \(row)")

                // The row as it is now, found by every value again, is the one a delete reaches.
                let now = try #require(try await connection.query("SELECT * FROM \(table) WHERE label = 'Puggle'").rows.first)
                let delete = try dialect.rowChangeStatements(RelationalRowChanges(deletes: [Self.rowKey(read.columns, now)]), table: details, literals: false)
                let deleted = try await Self.submit(delete, on: connection)
                #expect(deleted.committed && deleted.counts == [1], "\(delete.map(\.sql)) \(now)")
                let left = try await connection.query("SELECT at_time, label FROM \(table)").rows
                #expect(left.count == 1 && left.first?.last == "Pug")
            }
        }
    }

    // MARK: Helpers

    /// Runs `body` with a connection to dev of a session signed in to the stand-in's cluster as puggle, over TLS checked
    /// against the run's CA, and the session's dialect; then closes both, whichever way `body` ends.
    static func withConnection(_ body: (any RedshiftConnection, RedshiftDialect) async throws -> Void) async throws {
        try await RedshiftLive.withOverrides {
            let parts = try #require(RedshiftLive.parts(of: nil))
            let pem = try #require(RedshiftLive.caPEM)
            let profile = RedshiftProfile(name: "Live queries", deployment: .provisioned, host: parts.host, port: parts.port,
                                          database: parts.database, user: parts.user,
                                          tls: TLSSettings(caCertificate: CACertificate(fileName: "Redshift stand-in CA.pem", pem: pem)))
            let session = try await RedshiftConnector(appVersion: "1.0").open(profile, secrets: ConnectionSecrets(password: parts.password))
            do {
                let connection = try await session.openRedshiftConnection(to: parts.database)
                do {
                    try await body(connection, session.dialect as? RedshiftDialect ?? RedshiftDialect())
                } catch {
                    await connection.close()
                    throw error
                }
                await connection.close()
            } catch {
                await session.disconnect()
                throw error
            }
            await session.disconnect()
        }
    }

    /// A new table's name in public, unlike any other run's.
    static func newTable(_ kind: String) -> RelationalObjectRef {
        RelationalObjectRef(database: "dev", schema: "public", name: "puggledb_q_\(kind)_\(UInt32.random(in: 1...UInt32.max))")
    }

    /// Runs `body`, then drops the table whatever happened.
    static func dropping(_ table: String, on connection: any RedshiftConnection, _ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            _ = try? await connection.execute("ROLLBACK")
            _ = try? await connection.execute("DROP TABLE IF EXISTS \(table)")
            throw error
        }
        _ = try await connection.execute("DROP TABLE IF EXISTS \(table)")
    }

    /// What Submit does with a table tab's statements (`RelationalTableModel.runInTransaction` in the app): BEGIN, each
    /// statement, then COMMIT once each UPDATE, DELETE and read-back answered with one row, or ROLLBACK at the first that
    /// didn't. Returns each statement's count (nil for one that answered with several results) and results, and whether
    /// it committed.
    static func submit(_ statements: [(sql: String, parameters: [RelationalParameter])], on connection: any RedshiftConnection) async throws
        -> (counts: [Int?], results: [[RelationalResult]], committed: Bool) {
        _ = try await connection.execute("BEGIN")
        var counts: [Int?] = []
        var results: [[RelationalResult]] = []
        for statement in statements {
            let ran = try await connection.execute(statement.sql, parameters: statement.parameters, options: RelationalExecuteOptions())
            let count = ran.count == 1 ? ran[0].rowsAffected : nil
            counts.append(count)
            results.append(ran)
            if !statement.sql.hasPrefix("INSERT "), let count, count != 1 {
                _ = try await connection.execute("ROLLBACK")
                return (counts, results, false)
            }
        }
        _ = try await connection.execute("COMMIT")
        return (counts, results, true)
    }

    static func column(_ name: String, _ position: Int, _ type: String, _ category: RelationalValueCategory, nullable: Bool = true) -> RelationalColumnInfo {
        RelationalColumnInfo(name: name, position: position, type: RelationalColumnType(name: type, category: category), isNullable: nullable)
    }

    /// A row as a table tab found it: its columns' values by name.
    static func key(_ values: [String: String?]) -> RelationalRowChanges.RowKey {
        RelationalRowChanges.RowKey(values: Self.values(values))
    }

    /// A row read from the server as a table tab keeps it to find it by: each column's value as the server sent it.
    static func rowKey(_ columns: [RelationalColumn], _ row: RelationalRow) -> RelationalRowChanges.RowKey {
        RelationalRowChanges.RowKey(values: Dictionary(uniqueKeysWithValues: zip(columns, row).map { (ScalarName($0.0.name), $0.1) }))
    }

    /// Columns' values by name, as a table tab's changes hold them.
    static func values(_ values: [String: String?]) -> [ScalarName: String?] {
        Dictionary(uniqueKeysWithValues: values.map { (ScalarName($0.key), $0.value) })
    }
}
