import Foundation
import Testing
@testable import PuggleDBKit

/// Dumps and restores, copies, exports and imports on a live server (`PUGGLEDB_LIVE_PG_URI`) of schemas, tables and
/// columns whose names differ only in how an accent is written: PostgreSQL keeps them apart, and so must each transfer.
@Suite("PostgreSQL transfers of names that differ only in how an accent is written, live", .enabled(if: PGLive.isAvailable), .inPGTurns, .timeLimit(.minutes(3)))
struct PGEquivalentNamesLiveTests {
    static let composed = EquivalentNames.composed
    static let decomposed = EquivalentNames.decomposed

    static func quoted(_ name: String) -> String { PostgresSQL.quoteIdentifier(name) }

    /// Two schemas whose names differ only in how an accent is written, each with a table `t`; two such tables in
    /// `public`, the first with two such columns. Each table has a row count of its own.
    static var tables: String {
        let (one, other) = (quoted(composed), quoted(decomposed))
        return """
            CREATE SCHEMA \(one);
            CREATE SCHEMA \(other);
            CREATE TABLE \(one).t (id int PRIMARY KEY);
            INSERT INTO \(one).t SELECT generate_series(1, 1);
            CREATE TABLE \(other).t (id int PRIMARY KEY);
            INSERT INTO \(other).t SELECT generate_series(1, 2);
            CREATE TABLE public.\(one) (id int PRIMARY KEY, \(one) int, \(other) text);
            INSERT INTO public.\(one) SELECT n, n * 10, 'v' || n FROM generate_series(1, 3) n;
            CREATE TABLE public.\(other) (id int PRIMARY KEY);
            INSERT INTO public.\(other) SELECT generate_series(1, 4);
            """
    }

    /// Names in the order of their bytes, as `tableRows` lists them.
    static func inByteOrder(_ names: [String]) -> [String] { names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) } }

    /// Each table as "schema.name=rows", in the order of their bytes.
    static func tableRows(_ session: any PostgresSession, _ database: String) async throws -> [String] {
        let listed = try await session.query("""
            SELECT n.nspname, c.relname FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind = 'r' AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_toast%'
            ORDER BY convert_to(n.nspname, 'UTF8'), convert_to(c.relname, 'UTF8')
            """, in: database)
        var result: [String] = []
        for row in listed.rows {
            let (schema, name) = (row[0] ?? "", row[1] ?? "")
            let count = try await session.query("SELECT count(*) FROM " + quoted(schema) + "." + quoted(name), in: database).rows.first?.first ?? nil
            result.append(schema + "." + name + "=" + (count ?? "?"))
        }
        return result
    }

    /// The values of `public."é"`'s two columns whose names differ only in how an accent is written, row by row.
    static func columnValues(_ session: any PostgresSession, _ database: String) async throws -> String? {
        let sql = "SELECT string_agg(" + quoted(composed) + "::text || '/' || " + quoted(decomposed) + ", ',' ORDER BY id) FROM public." + quoted(composed)
        return try await session.query(sql, in: database).rows.first?.first ?? nil
    }

    private func restore(_ file: URL) async throws -> [String] {
        var tables: [String] = []
        try await PGLive.withScratchDatabase { target, database in
            let connection = try await target.openConnection(to: database)
            let restored = try await PGScriptRunner(options: .init(stopsOnError: true)).run(.file(file), on: connection)
            await connection.close()
            #expect(restored.failed == 0, "\(restored.issues)")
            tables = try await Self.tableRows(target, database)
            if tables.contains(where: { EquivalentNames.same($0, "public." + Self.composed + "=3") }) {
                #expect(try await Self.columnValues(target, database) == "10/v1,20/v2,30/v3")
            }
        }
        return tables
    }

    @Test("Tables, schemas and a database dumped and restored keep each name that differs from another only in how an accent is written: catches one of them left out, or dumped when it wasn't chosen")
    func dumpAndRestore() async throws {
        try await PGLive.withScratchDatabase { source, database in
            _ = try await source.execute(Self.tables, in: database)
            let expected = try await Self.tableRows(source, database)
            #expect(expected.count == 4)
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let refs = [(Self.composed, "t"), (Self.decomposed, "t"), ("public", Self.composed), ("public", Self.decomposed)].map {
                PGRelationRef(database: database, schema: $0.0, name: $0.1)
            }
            let scopes: [(String, PGDumpJob.Scope)] = [("tables", .relations(refs)), ("schemas", .schemas(database: database, [Self.composed, Self.decomposed, "public"])),
                                                       ("database", .database(database))]
            for (name, scope) in scopes {
                let file = folder.appendingPathComponent(name + ".sql")
                let dumped = try await PGDumpJob(scope: scope, file: file).run(session: source)
                #expect(dumped.issues.isEmpty && dumped.documents == 10, "\(name): \(dumped.documents) rows, \(dumped.issues)")
                #expect(EquivalentNames.bytes(try await restore(file)) == EquivalentNames.bytes(expected), "\(name)")
            }
            let file = folder.appendingPathComponent("one schema.sql")
            _ = try await PGDumpJob(scope: .schemas(database: database, [Self.decomposed]), file: file).run(session: source)
            #expect(EquivalentNames.bytes(try await restore(file)) == EquivalentNames.bytes([Self.decomposed + ".t=2"]))
        }
    }

    @Test("Two tables whose names differ only in how an accent is written are both copied, each with its rows: catches the second left out")
    func copy() async throws {
        try await PGLive.withScratchDatabase { source, sourceDatabase in
            _ = try await source.execute(Self.tables, in: sourceDatabase)
            try await PGLive.withScratchDatabase { target, targetDatabase in
                _ = try await target.execute("CREATE SCHEMA sales", in: targetDatabase)
                let refs = [Self.composed, Self.decomposed].map { PGRelationRef(database: sourceDatabase, schema: "public", name: $0) }
                let report = try await PGTableCopy(sources: refs, targetDatabase: targetDatabase, targetSchema: "sales").run(from: source, to: target)
                #expect(report.failed == 0 && report.issues.isEmpty, "\(report.issues)")
                let copied = try await Self.tableRows(target, targetDatabase)
                #expect(EquivalentNames.bytes(copied) == EquivalentNames.bytes(Self.inByteOrder(["sales." + Self.composed + "=3", "sales." + Self.decomposed + "=4"])))
            }
        }
    }

    @Test("Two tables whose names differ only in how an accent is written are both exported, each to a file of its own: catches the second left out")
    func export() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute(Self.tables, in: database)
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let refs = [Self.composed, Self.decomposed].map { PGRelationRef(database: database, schema: "public", name: $0) }
            let report = try await PGExportJob(source: .relations(refs), format: .csv(CSVExportOptions()), destination: .folder(folder)).run(session: session)
            #expect(report.documents == 7 && report.issues.isEmpty, "\(report.documents) rows, \(report.issues)")
            #expect(try TransferTest.fileNames(in: folder).count == 2)
        }
    }

    @Test("A file whose columns differ only in how an accent is written goes into the table's columns of those names, and files going into two such new tables make both: catches the import refused, or the second file waiting for the first's table")
    func imports() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute(Self.tables, in: database)
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("rows.csv")
            try Data(("id," + Self.decomposed + "," + Self.composed + "\n4,v4,40\n").utf8).write(to: file)
            let target = PGRelationRef(database: database, schema: "public", name: Self.composed)
            let report = try await PGImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: target).run(session: session)
            #expect(report.documents == 1 && report.failed == 0, "\(report.issues)")
            #expect(try await Self.columnValues(session, database) == "10/v1,20/v2,30/v3,40/v4")

            let jobs = [Self.composed, Self.decomposed].map { name in
                (name: name + ".csv", job: PGImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""),
                                                       target: PGRelationRef(database: database, schema: "public", name: "new " + name), createsTable: true))
            }
            let many = try await PGImportJob.run(jobs, session: session)
            #expect(many.documents == 2 && many.failed == 0, "\(many.issues)")
            let made = try await Self.tableRows(session, database).filter { $0.hasPrefix("public.new ") }
            #expect(EquivalentNames.bytes(made) == EquivalentNames.bytes(Self.inByteOrder(["public.new " + Self.composed + "=1", "public.new " + Self.decomposed + "=1"])))
        }
    }
}
