import Foundation
import Testing
@testable import PuggleDBKit

/// Two names that differ only in how an accent is written: `é` as one scalar, and `e` with U+0301 joined to it. Swift's
/// `String` takes them for one name; PostgreSQL and MongoDB keep them as two.
enum EquivalentNames {
    static let composed = "\u{E9}"
    static let decomposed = "e" + "\u{301}"

    /// Whether two names are the same scalar by scalar.
    static func same(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }

    /// Whether `text` holds `part`, byte for byte.
    static func holds(_ text: String, _ part: String) -> Bool { Data(text.utf8).range(of: Data(part.utf8)) != nil }

    /// The names as their UTF-8 bytes, which `#expect` compares as they are.
    static func bytes(_ names: [String]) -> [[UInt8]] { names.map { Array($0.utf8) } }
}

/// PostgreSQL's transfers with tables, schemas and columns whose names differ only in how an accent is written: each is
/// its own, as the server has it.
@Suite("PostgreSQL transfers: names that differ only in how an accent is written", .timeLimit(.minutes(1)))
struct PGEquivalentNamesTests {
    static let composed = EquivalentNames.composed
    static let decomposed = EquivalentNames.decomposed
    static let one = PGRelationRef(database: "shop", schema: "public", name: composed)
    static let other = PGRelationRef(database: "shop", schema: "public", name: decomposed)

    /// A table with an `id` column, or the columns given.
    static func table(_ ref: PGRelationRef, oid: UInt32, columns: [String] = ["id"]) -> PGTableDetails {
        PGTableDetails(relation: PGRelation(ref: ref, kind: .table, oid: oid),
                       columns: columns.enumerated().map { PGTransferTest.info($1, $0 + 1, PGTypeOID.int4, "integer") })
    }

    /// The catalog as these schemas and tables say, telling names apart by their scalars as PostgreSQL does.
    static func services(_ tables: [PGTableDetails], schemas: [PGSchema] = [PGSchema(name: "public")]) -> PGTransferServices {
        @Sendable func same(_ lhs: PGRelationRef, _ rhs: PGRelationRef) -> Bool {
            EquivalentNames.same(lhs.database, rhs.database) && EquivalentNames.same(lhs.schema, rhs.schema) && EquivalentNames.same(lhs.name, rhs.name)
        }
        @Sendable func table(_ ref: PGRelationRef) throws -> PGTableDetails {
            guard let found = tables.first(where: { same($0.relation.ref, ref) }) else {
                throw PGError(PGNotice(severity: "ERROR", code: "42P01", message: "relation \"\(ref.qualifiedName)\" does not exist"))
            }
            return found
        }
        return PGTransferServices(
            columns: { ref, _ in (try? table(ref))?.columns ?? [] },
            details: { ref, _ in try table(ref) },
            definition: { _, _ in throw PGError(PGNotice(severity: "ERROR", code: "42704", message: "no definition")) },
            schemas: { _, _ in schemas },
            relations: { schema, _, _ in tables.map(\.relation).filter { EquivalentNames.same($0.ref.schema, schema) } },
            functions: { _, _, _ in [] },
            types: { _, _, _ in [] },
            extensions: { _, _ in [] },
            selectSQL: { query in "SELECT * FROM " + query.relation.qualifiedName },
            countSQL: { query in "SELECT count(*) FROM " + query.relation.qualifiedName }
        )
    }

    /// A server whose every table sends one row, and that counts none.
    static func session(host: String = "source.test", copiedIn: LockedValue<[String]>? = nil, existing: [String] = []) -> FakePostgresSession {
        FakePostgresSession(profile: PostgresProfile(name: host, hosts: [PostgresHost(host: host)]), copyOutData: { _ in Data("1\n".utf8) }, checkCopyIn: { sql, _ in
            copiedIn?.withLock { $0.append(sql) }
        }, respond: { sql, parameters, _ in
            if sql.hasPrefix("SELECT c.relkind") {
                let name = parameters.last.flatMap { $0 } ?? ""
                return [PGResult.rows(["relkind"], existing.contains { EquivalentNames.same($0, name) } ? [["r"]] : [])]
            }
            if sql.contains("reltuples") { return [PGResult.rows(["reltuples"], [["-1"]])] }
            if sql.hasPrefix("SELECT count(*)") { return [PGResult.rows(["count"], [["0"]])] }
            return [PGResult()]
        })
    }

    private func dump(_ scope: PGDumpJob.Scope, services: PGTransferServices) async throws -> String {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let job = PGDumpJob(scope: scope, file: folder.appendingPathComponent("shop.sql"))
        _ = try await job.run(session: Self.session(), stop: TransferStopSignal(), progress: { _ in }, services: services, now: TaskTest.runTime)
        return try String(contentsOf: job.file, encoding: .utf8)
    }

    // MARK: Dumps

    @Test("A dump of two tables whose names differ only in how an accent is written makes both: catches the second taken for the first and left out")
    func dumpsBothTables() async throws {
        let text = try await dump(.relations([Self.one, Self.other]),
                                  services: Self.services([Self.table(Self.one, oid: 1), Self.table(Self.other, oid: 2)]))
        #expect(EquivalentNames.holds(text, "CREATE TABLE " + Self.one.qualifiedName + " ("))
        #expect(EquivalentNames.holds(text, "CREATE TABLE " + Self.other.qualifiedName + " ("))
    }

    @Test("A dump of tables in two schemas whose names differ only in how an accent is written makes both schemas: catches one schema left for a restore to miss")
    func dumpsBothSchemas() async throws {
        let first = PGRelationRef(database: "shop", schema: Self.composed, name: "t")
        let second = PGRelationRef(database: "shop", schema: Self.decomposed, name: "t")
        let text = try await dump(.relations([first, second]), services: Self.services([Self.table(first, oid: 1), Self.table(second, oid: 2)],
                                                                                      schemas: [PGSchema(name: Self.composed), PGSchema(name: Self.decomposed)]))
        for schema in [Self.composed, Self.decomposed] {
            #expect(EquivalentNames.holds(text, "CREATE SCHEMA IF NOT EXISTS " + PostgresSQL.quoteIdentifier(schema) + ";"))
        }
        #expect(EquivalentNames.holds(text, "CREATE TABLE " + first.qualifiedName + " ("))
        #expect(EquivalentNames.holds(text, "CREATE TABLE " + second.qualifiedName + " ("))
    }

    @Test("A dump of one schema leaves out another whose name differs only in how an accent is written: catches both dumped when one was chosen")
    func dumpsOnlyTheChosenSchema() async throws {
        let first = PGRelationRef(database: "shop", schema: Self.composed, name: "t")
        let second = PGRelationRef(database: "shop", schema: Self.decomposed, name: "t")
        let text = try await dump(.schemas(database: "shop", [Self.composed]),
                                  services: Self.services([Self.table(first, oid: 1), Self.table(second, oid: 2)],
                                                          schemas: [PGSchema(name: Self.composed, owner: "app"), PGSchema(name: Self.decomposed, owner: "app")]))
        #expect(EquivalentNames.holds(text, "CREATE SCHEMA " + PostgresSQL.quoteIdentifier(Self.composed) + ";"))
        #expect(!EquivalentNames.holds(text, "CREATE SCHEMA " + PostgresSQL.quoteIdentifier(Self.decomposed) + ";"))
        #expect(EquivalentNames.holds(text, "CREATE TABLE " + first.qualifiedName + " ("))
        #expect(!EquivalentNames.holds(text, "CREATE TABLE " + second.qualifiedName + " ("))
    }

    @Test("A standalone index whose name differs from a constraint's only in how an accent is written is still made: catches it taken for the constraint's own")
    func standaloneIndex() {
        var details = Self.table(Self.one, oid: 1, columns: ["id", "v"])
        details.constraints = [PGConstraint(name: Self.composed, kind: .unique, columns: ["v"], definition: "UNIQUE (v)")]
        details.indexes = [PGIndex(name: Self.composed, keys: ["v"], isUnique: true, definition: "CREATE UNIQUE INDEX x ON t (v)"),
                           PGIndex(name: Self.decomposed, keys: ["v"], definition: "CREATE INDEX y ON t (v)")]
        #expect(EquivalentNames.bytes(PGTableDefinition.standaloneIndexes(details).map(\.name)) == EquivalentNames.bytes([Self.decomposed]))
    }

    // MARK: Copies

    @Test("A copy of two tables whose names differ only in how an accent is written makes and fills both: catches the second taken for the first and left out")
    func copiesBothTables() async throws {
        let copiedIn = LockedValue<[String]>([])
        let job = PGTableCopy(sources: [Self.one, Self.other], targetDatabase: "warehouse", targetSchema: "sales")
        let report = try await job.run(from: Self.session(), to: Self.session(host: "target.test", copiedIn: copiedIn), stop: TransferStopSignal(),
                                       progress: { _ in }, services: Self.services([Self.table(Self.one, oid: 1), Self.table(Self.other, oid: 2)]))
        #expect(report.parts.count == 2 && report.failed == 0, "\(report.issues)")
        let targets = [Self.composed, Self.decomposed].map { PGRelationRef(database: "warehouse", schema: "sales", name: $0) }
        #expect(EquivalentNames.bytes(copiedIn.value) == EquivalentNames.bytes(targets.map { "COPY " + $0.qualifiedName + " (id) FROM STDIN" }))
    }

    @Test("A copy into a table that's there leaves out a column it lacks, though its name differs from one it has only in how an accent is written: catches rows sent to a column that isn't there")
    func copiesOnlyColumnsThere() async throws {
        let copiedIn = LockedValue<[String]>([])
        let target = PGRelationRef(database: "warehouse", schema: "sales", name: "t")
        let source = PGRelationRef(database: "shop", schema: "public", name: "t")
        let job = PGTableCopy(sources: [source], targetDatabase: "warehouse", targetSchema: "sales")
        let report = try await job.run(from: Self.session(), to: Self.session(host: "target.test", copiedIn: copiedIn, existing: ["t"]), stop: TransferStopSignal(),
                                       progress: { _ in },
                                       services: Self.services([Self.table(source, oid: 1, columns: ["id", Self.composed, Self.decomposed]),
                                                                Self.table(target, oid: 2, columns: ["id", Self.composed])]))
        #expect(report.failed == 0, "\(report.issues)")
        #expect(EquivalentNames.bytes(copiedIn.value)
                    == EquivalentNames.bytes(["COPY " + target.qualifiedName + " (id, " + PostgresSQL.quoteIdentifier(Self.composed) + ") FROM STDIN"]))
    }

    // MARK: Exports and imports

    @Test("An export of two tables whose names differ only in how an accent is written writes both: catches the second taken for a repeat and left out")
    func exportsBothTables() {
        let parts = PGExportPlanning.parts(.relations([Self.one, Self.other, Self.one]))
        #expect(EquivalentNames.bytes(parts.map(\.name)) == EquivalentNames.bytes([Self.composed, Self.decomposed]))
    }

    @Test("An import matches a file's columns to the table's whose names differ only in how an accent is written, each to its own with its type: catches the import refused as two columns going into one")
    func importPlan() throws {
        let table: [(name: String, type: String)] = [(Self.composed, "integer"), (Self.decomposed, "text")]
        let byName = try PGImportPlan.make(fileColumns: [Self.composed, Self.decomposed], table: table, mapping: [], target: Self.one)
        #expect(EquivalentNames.bytes(byName.columns.map(\.name)) == EquivalentNames.bytes([Self.composed, Self.decomposed]))
        #expect(byName.columns.map(\.type) == ["integer", "text"])
        let mapped = try PGImportPlan.make(fileColumns: ["a", "b"], table: table, mapping: [Self.decomposed, Self.composed], target: Self.one)
        #expect(EquivalentNames.bytes(mapped.columns.map(\.name)) == EquivalentNames.bytes([Self.decomposed, Self.composed]))
        #expect(mapped.columns.map(\.type) == ["text", "integer"])
    }

    @Test("A CSV header's names that differ only in how an accent is written stay as they are: catches the second renamed with _2")
    func headerNames() {
        #expect(EquivalentNames.bytes(PGImportReader.columnNames([Self.composed, Self.decomposed, Self.composed]))
                    == EquivalentNames.bytes([Self.composed, Self.decomposed, Self.composed + "_2"]))
    }

    @Test("A JSON object's keys that differ only in how an accent is written are two columns, each with its own value: catches the second key's value written over the first's")
    func jsonKeys() throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("rows.json")
        try Data(("[{\"" + Self.composed + "\": 1, \"" + Self.decomposed + "\": 2}]").utf8).write(to: file)
        var reader = try PGImportReader(file, format: .json, columns: nil, chunkSize: 64)
        guard case .row(let values, _)? = try reader.next(growing: true) else {
            Issue.record("no row")
            return
        }
        #expect(EquivalentNames.bytes(reader.columns) == EquivalentNames.bytes([Self.composed, Self.decomposed]))
        #expect(values == ["1", "2"])
    }

    @Test("Files going into two tables whose names differ only in how an accent is written each make or empty their own: catches the second waiting for the first's and only adding to it")
    func scheduleTargets() {
        let items = [Self.composed, Self.decomposed].map {
            ParallelImport.Item(name: $0 + ".csv", bytes: 10, target: "shop.public." + $0, preparesTarget: true)
        }
        let schedule = ImportSchedule(items: items, concurrency: ImportConcurrency(maxRunning: 4, byteBudget: 1 << 40))
        #expect(schedule.isFirstOfTarget(0) && schedule.isFirstOfTarget(1))
        #expect(schedule.waiting(for: 1) == nil)
    }

    @Test("Names that differ only in how an accent is written are two tables: catches a set of tables, or a dictionary by table, holding one")
    func relationRefs() {
        #expect(Self.one != Self.other)
        #expect(Set([Self.one, Self.other, Self.one]).count == 2)
        #expect(Dictionary([(Self.one, 1), (Self.other, 2)], uniquingKeysWith: { first, _ in first })[Self.other] == 2)
    }
}
