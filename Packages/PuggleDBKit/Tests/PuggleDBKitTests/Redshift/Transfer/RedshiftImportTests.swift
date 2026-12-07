import Foundation
import Testing
@testable import PuggleDBKit

/// Imports into Amazon Redshift: rows as INSERT statements sized by their bytes in Redshift's transaction, every row
/// checked before it's sent (a refused row would end the transaction), Truncate First as a DELETE, and Redshift's types
/// for a new table.
@Suite("Redshift imports", .timeLimit(.minutes(1)))
struct RedshiftImportTests {
    private static let target = RelationalObjectRef(database: "dev", schema: "public", name: "imported")

    /// Imports `text` into a new table, the server describing its columns as `described` (nil: as guessed).
    private static func run(_ text: String, name: String = "rows.csv", format: RelationalImportFormat = .csv(delimiter: "", hasHeader: true, nullText: "NULL"),
                            described: [(String, RelationalColumnType)]? = nil, configure: (inout RelationalImportJob) -> Void = { _ in },
                            respond: @escaping @Sendable (String, String) throws -> [RelationalEvent]? = { _, _ in nil }) async throws
        -> (report: TransferReport, session: ScriptedRelationalSession) {
        try await RelationalTransferTest.withFolder { folder in
            let file = try RelationalTransferTest.file(name, text, in: folder)
            var job = RelationalImportJob(file: file, format: format, target: Self.target)
            job.createsTable = true
            configure(&job)
            let session = RedshiftTransferTest.session { sql, database in
                if let events = try respond(sql, database) { return events }
                guard sql.hasSuffix("WHERE 1 = 0"), let described else { return nil }
                return Scripted.resultSet(described.map(\.0), [], types: described.map(\.1))
            }
            return (try await job.run(session: session), session)
        }
    }

    private static func inserts(_ session: ScriptedRelationalSession) -> [String] {
        RedshiftTransferTest.statements(session).filter { $0.hasPrefix("INSERT") }
    }

    @Test("A new table's rows go in as one INSERT in Redshift's transaction, with the types guessed for Redshift and every value in Redshift's literals: catches a backslash read as an escape, or JSON saved as a string")
    func newTable() async throws {
        let (report, session) = try await Self.run("id,price,note,doc\n1,3.50,it's a \\ path,\"{\"\"a\"\":1}\"\n2,12,plain,[]\n")
        #expect(Self.inserts(session) == ["INSERT INTO " + RedshiftTransferTest.name(Self.target) + " (" + RedshiftTransferTest.columns("id", "price", "note", "doc")
            + ") VALUES " + #"(1, 3.50, 'it''s a \\ path', JSON_PARSE('{"a":1}')), (2, 12, 'plain', JSON_PARSE('[]'))"#])
        let sent = session.calls.filter(\.isDedicated).map(\.sql)
        #expect(sent.first == "BEGIN" && sent.last == "COMMIT")
        #expect(report.documents == 2 && report.failed == 0 && report.notes.isEmpty)
    }

    @Test("Rows Redshift would refuse are left out before anything is sent, each reported by its row, and the rest go in: catches one bad value ending the whole import's transaction")
    func checkedRows() async throws {
        let csv = "code,label,doc,bytes\n"
            + "abc,short,{},00ff\n"
            + "é,ok,{},00\n"
            + "ab,日本,{},00\n"
            + "ab,ok,not json,00\n"
            + "ab,ok,[],0g\n"
            + "xyz,ok,null,0011223344\n"
            + "de,fine,\"{\"\"k\"\":\"\"v\"\"}\",NULL\n"
        let (report, session) = try await Self.run(csv, described: [
            ("code", RedshiftTransferTest.type("character(3)", .text)),
            ("label", RedshiftTransferTest.type("character varying(5)", .text)),
            ("doc", RedshiftTransferTest.superType),
            ("bytes", RedshiftTransferTest.type("varbyte(4)")),
        ]) { job in
            job.createColumns = [.init(name: "code", type: "char(3)"), .init(name: "label", type: "varchar(5)"), .init(name: "doc", type: "super"),
                                 .init(name: "bytes", type: "varbyte(4)")]
        }
        #expect(report.documents == 2 && report.failed == 5)
        #expect(report.issues.map(\.location) == ["row 3", "row 4", "row 5", "row 6", "row 7"])
        let messages = report.issues.map(\.message)
        #expect(messages.first == "“code”: Amazon Redshift’s CHAR holds single-byte characters only, and “é” isn’t one. A VARCHAR column takes it.")
        #expect(messages.dropFirst().first == "“label”: That’s 6 bytes, but character varying(5) holds 5: Amazon Redshift counts its length in bytes.")
        #expect(messages.dropFirst(2).first?.hasPrefix("“doc”: That isn’t JSON, which a SUPER column takes:") == true)
        #expect(messages.dropFirst(3).first == "“bytes”: That isn’t hex, which a VARBYTE column takes: two digits from 0 to 9 and a to f for each byte.")
        #expect(messages.dropFirst(4).first == "“bytes”: That’s 5 bytes, but varbyte(4) holds 4.")
        // The value checks leave the refused rows out before the rows are batched, so the two that fit go in one statement.
        let head = "INSERT INTO " + RedshiftTransferTest.name(Self.target) + " (" + RedshiftTransferTest.columns("code", "label", "doc", "bytes") + ") VALUES "
        #expect(Self.inserts(session) == [head + "('abc', 'short', JSON_PARSE('{}'), FROM_HEX('00ff')), " + #"('de', 'fine', JSON_PARSE('{"k":"v"}'), NULL)"#])
        #expect(session.sentSQL.last == "COMMIT")
    }

    @Test("When Redshift refuses a statement, the transaction is over, so the import fails and keeps nothing: catches an import that reports rows Redshift rolled back")
    func serverRefusal() async throws {
        let error = await #expect(throws: TransferError.self) {
            _ = try await Self.run("id,note\n1,fine\n2,doom\n", respond: { sql, _ in
                guard sql.hasPrefix("INSERT") else { return nil }
                return RedshiftTransferTest.refusal("Value too long for character type")
            })
        }
        #expect(error?.message == "The server ended the import’s transaction when a row failed, so nothing was imported: Value too long for character type")
    }

    @Test("Truncate First deletes the old rows inside the import's transaction, never with TRUNCATE, which would commit it, and the report says why: catches a failed import that leaves the table empty")
    func truncateFirstDeletes() async throws {
        let (report, session) = try await Self.run("id\n1\n", configure: { $0.truncatesFirst = true })
        let sent = session.calls.filter(\.isDedicated).map(\.sql)
        #expect(!sent.contains { $0.uppercased().hasPrefix("TRUNCATE") })
        let delete = try #require(sent.firstIndex(of: "DELETE FROM " + RedshiftTransferTest.name(Self.target)))
        let insert = try #require(sent.firstIndex { $0.hasPrefix("INSERT") })
        #expect(sent.first == "BEGIN" && delete < insert && sent.last == "COMMIT")
        #expect(report.notes == ["Truncate First deleted the table’s old rows inside the import’s transaction, as Amazon Redshift’s TRUNCATE commits at once. "
            + "Redshift reclaims their space with its automatic VACUUM DELETE."])
    }

    @Test("Several tables emptied together are each deleted from, in order")
    func emptyingSeveral() {
        let other = RelationalObjectRef(database: "dev", schema: "sales", name: "lines")
        #expect(RedshiftTableImports.emptyingStatements([Self.target, other], dialect: RedshiftTransferTest.dialect)
            == ["DELETE FROM " + RedshiftTransferTest.name(Self.target), "DELETE FROM " + RedshiftTransferTest.name(other)])
    }

    @Test("An IDENTITY column can't take a file's values, and the import says so before anything is sent; a column GENERATED BY DEFAULT AS IDENTITY can")
    func identityColumns() throws {
        let always = RelationalTransferTest.column("id", RedshiftTransferTest.bigint, isNullable: false, identity: .always)
        let error = try #require(throws: TransferError.self) {
            _ = try RedshiftTableImports.sending(columns: [always, RelationalTransferTest.column("note", RedshiftTransferTest.varchar, position: 2)],
                                                 dialect: RedshiftTransferTest.dialect)
        }
        #expect(error.message == "“id” is an IDENTITY column, which Amazon Redshift numbers itself, so it can’t take the file’s values. Skip it in the mapping "
            + "and Redshift numbers the rows, or import into a column made GENERATED BY DEFAULT AS IDENTITY, which keeps them.")
        let byDefault = RelationalTransferTest.column("id", RedshiftTransferTest.bigint, isNullable: false, identity: .byDefault)
        let sending = try RedshiftTableImports.sending(columns: [byDefault], dialect: RedshiftTransferTest.dialect)
        #expect(sending.loader is RedshiftInsertLoader)
        // A row the checks refused wasn't sent, so the transaction goes on; anything the server says ends it.
        #expect(!sending.endsTransaction(TransferError("refused")) && sending.endsTransaction(RelationalStatementError(Scripted.error("refused"))))
    }

    @Test("A big import's report says COPY from Amazon S3 is faster, and an import of several files says it once for all of them")
    func copyAdvice() async throws {
        #expect(RedshiftTableImports.notes(.init(rows: 99_999, emptied: false)).isEmpty)
        #expect(RedshiftTableImports.notes(.init(rows: 100_000, emptied: false)) == ["The 100,000 rows went in as INSERT statements, as Amazon Redshift reads files "
            + "only from Amazon S3 and the like. For files this big, COPY from S3 is much faster."])
        var job = RelationalImportJob(file: URL(fileURLWithPath: "/tmp/rows.csv"), format: .json, target: Self.target)
        job.truncatesFirst = true
        let report = try await RedshiftTableImports.importingSeveral {
            var total = TransferReport()
            for count in [60_000, 50_000] {
                let one = try await RedshiftTableImports.importing(job) { TransferReport(documents: count) }
                #expect(one.notes.count == 1)
                total.documents += one.documents
            }
            return total
        }
        #expect(report.notes == RedshiftTableImports.notes(.init(rows: 110_000, emptied: true)) && report.notes.count == 2)
    }

    @Test("Redshift's types for what an import finds: BIGINT for whole numbers, DECIMAL of 18 or 38 digits, SUPER for JSON, and VARCHAR sized in bytes")
    func guessedTypes() {
        #expect(RedshiftTransferTypes.name(for: .integer) == "bigint" && RedshiftTransferTypes.name(for: .bigInteger) == "bigint")
        #expect(RedshiftTransferTypes.name(for: .decimal(precision: 5, scale: 2)) == "decimal(18,2)")
        #expect(RedshiftTransferTypes.name(for: .decimal(precision: 30, scale: 4)) == "decimal(38,4)")
        #expect(RedshiftTransferTypes.name(for: .floatingPoint) == "double precision" && RedshiftTransferTypes.name(for: .boolean) == "boolean")
        #expect(RedshiftTransferTypes.name(for: .timestamp(fractionDigits: 3)) == "timestamp")
        #expect(RedshiftTransferTypes.name(for: .timestampWithTimeZone(fractionDigits: 0)) == "timestamptz")
        #expect(RedshiftTransferTypes.name(for: .uuid) == "varchar(36)" && RedshiftTransferTypes.name(for: .json) == "super")
        #expect(RedshiftTransferTypes.name(for: .text(length: 50)) == "varchar(256)")
        #expect(RedshiftTransferTypes.name(for: .text(length: 86)) == "varchar(1024)")
        #expect(RedshiftTransferTypes.name(for: .text(length: 5000)) == "varchar(16384)")
        #expect(RedshiftTransferTypes.name(for: .text(length: 30000)) == "varchar(65535)")
    }

    @Test("The query that tells two connections' tables apart names the namespace, the database and the table, folded to lower case as Redshift folds names")
    func identitySQL() {
        let ref = RelationalObjectRef(database: "dev", schema: "Sales", name: "O'Brien")
        #expect(RedshiftTransferTypes.identitySQL(for: ref, caseSensitive: false) == "SELECT current_namespace, current_database(), (SELECT c.oid FROM "
            + "pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'sales' AND c.relname = 'o''brien')")
        #expect(RedshiftTransferTypes.identitySQL(for: ref, caseSensitive: true).hasSuffix("WHERE n.nspname = 'Sales' AND c.relname = 'O''Brien')"))
        #expect(RedshiftTransferTypes.asciiLowercased("ÄBC_Ü") == "Äbc_Ü")
    }

    @Test("The loader checks a row for NULL in a NOT NULL column and text past its VARCHAR's bytes, and leaves the other values to the import's value check, so no value gets two messages")
    func loaderChecks() {
        let notNull = RelationalTransferTest.column("id", RedshiftTransferTest.bigint, isNullable: false)
        let note = RelationalTransferTest.column("note", RedshiftTransferTest.type("varchar(2)"), position: 2)
        #expect(RedshiftImportChecks.problem([nil, "abc"], columns: [notNull, note])
            == "“id”: the column doesn’t take NULL. “note”: That’s 3 bytes, but varchar(2) holds 2: Amazon Redshift counts its length in bytes.")
        #expect(RedshiftImportChecks.problem(["1", nil], columns: [notNull, note]) == nil)
        #expect(RedshiftImportChecks.problem(["1", "ab   "], columns: [notNull, note]) == nil)
        let others = [RelationalTransferTest.column("code", RedshiftTransferTest.type("character(1)", .text)),
                      RelationalTransferTest.column("doc", RedshiftTransferTest.superType, position: 2),
                      RelationalTransferTest.column("bytes", RedshiftTransferTest.type("varbyte(1)"), position: 3)]
        #expect(RedshiftImportChecks.problem(["é", "not json", "zz"], columns: others) == nil)
    }

    @Test("Text past 65,535 bytes in a column the import guessed, which widens no further, is left out by its row before anything is sent, and the rest go in: catches one long value ending the whole import's transaction")
    func guessedTextPastTheLongestVarchar() async throws {
        let long = String(repeating: "ü", count: 40_000)
        let (report, session) = try await Self.run("id,note\n1,short\n2," + long + "\n3,fine\n")
        #expect(report.documents == 2 && report.failed == 1)
        #expect(report.issues.map(\.location) == ["row 3"])
        #expect(report.issues.first?.message == "“note”: That’s 80,000 bytes, but varchar(65535) holds 65,535: Amazon Redshift counts its length in bytes.")
        let head = "INSERT INTO " + RedshiftTransferTest.name(Self.target) + " (" + RedshiftTransferTest.columns("id", "note") + ") VALUES "
        #expect(Self.inserts(session) == [head + "(1, 'short')", head + "(3, 'fine')"])
        #expect(session.sentSQL.last == "COMMIT")
    }
}
