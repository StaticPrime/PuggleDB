import Foundation
import Testing
@testable import PuggleDBKit

/// Names and values with line breaks, or with a scalar joined to their quotes, in dumps, copies and imports.
@Suite("PostgreSQL transfer quoting", .timeLimit(.minutes(1)))
struct PGTransferQuotingTests {
    private typealias Server = PGServerReading

    /// A script's statements and commands, as Run SQL File reads them.
    private static func items(_ script: String) throws -> [String] {
        var reader = PGScriptReader(MemoryChunkSource(Array(script.utf8), chunkSize: 7))
        var items: [String] = []
        while let item = try reader.next() {
            switch item {
            case .statement(let text, _), .command(let text, _): items.append(text)
            case .copyFromStdin(let text, _):
                items.append(text)
                while try reader.copyData(maxBytes: 64) != nil {}
            }
        }
        return items
    }

    // MARK: Comments

    /// Names that would end a `--` comment where they hold a line break, also one Swift joins to what follows it.
    static let brokenNames = ["x\nDROP TABLE prod; --", "x\rDROP TABLE prod; --", "x\r\nDROP TABLE prod; --", "x\n\u{301}\nDROP TABLE prod; --", "x\r\u{301};DROP TABLE prod; --",
                              "x\n\\! rm -rf /", "x\r\\! rm -rf /"]

    @Test("A name's line breaks are spaces in a dump's comments: catches the rest of a name run as SQL when the dump is restored", arguments: brokenNames)
    func comments(name: String) throws {
        func script(_ name: String) throws -> String {
            var script = PGDumpScript(sink: .text(), drops: true)
            try script.header(database: name, server: "17.2", searchPath: "public", date: TaskTest.runTime)
            try script.section("Table public." + name)
            try script.footer()
            return try script.sink.finish() ?? ""
        }
        let text = try script(name)
        #expect(try Self.items(text) == Self.items(script("plain")), "\(text)")
        let spaced = name.unicodeScalars.map { $0 == "\n" || $0 == "\r" ? " " : String($0) }.joined()
        #expect(text.unicodeScalars.contains("\r") == false && text.contains("-- Table public." + spaced + "\n"), "\(text)")
    }

    @Test("A table named with a line break is dumped as one table, with its rows: catches its name's end run as SQL on restore", arguments: brokenNames)
    func dump(name: String) async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func dump(_ name: String) async throws -> [String] {
            let ref = PGRelationRef(database: name, schema: "public", name: name)
            let details = PGTableDetails(relation: PGRelation(ref: ref, kind: .table, oid: 16_400, comment: name),
                                         columns: [PGTransferTest.info("id", 1, PGTypeOID.int4, "integer", comment: name)])
            let session = FakePostgresSession(copyOutData: { _ in Data("1\n".utf8) }, respond: { sql, _, _ in
                sql.contains("_privilege(") ? [PGResult.rows(["may"], [["true"]])] : [PGResult()]
            })
            let services = PGTransferTest.services(details: [details], schemas: [PGSchema(name: "public"), PGSchema(name: name)], relations: ["public": [details.relation]])
            let file = folder.appendingPathComponent(UUID().uuidString + ".sql")
            _ = try await PGDumpJob(scope: .database(name), includesDrops: true, file: file)
                .run(session: session, stop: TransferStopSignal(), progress: { _ in }, services: services, now: TaskTest.runTime)
            return try Self.items(String(contentsOf: file, encoding: .utf8))
        }
        let items = try await dump(name)
        #expect(items.count == (try await dump("plain")).count && items.allSatisfy { !$0.hasPrefix("DROP TABLE prod") && !$0.hasPrefix("\\") }, "\(items)")
        #expect(items.contains { $0.hasPrefix("COPY public.") && Server.names($0) == [Server.scalars(name)] })
    }

    @Test("A comment or a name a mark starts is read where a script holds it, also on a COPY's own line: catches the statement after the data taken for the comment's end", arguments: PGJoiner.all)
    func scripts(joiner: PGJoiner) throws {
        let mark = joiner("")
        for (rest, statements) in [(" --" + mark + " note", []), (" SELECT 1; --" + mark + " note", ["SELECT 1;"]), (" SELECT 1; -- note", ["SELECT 1;"])] {
            let items = try Self.items("COPY t FROM stdin;" + rest + "\n1\n\\.\nDELETE FROM t;\nSELECT 2;\n")
            #expect(items == ["COPY t FROM stdin;"] + statements + ["DELETE FROM t;", "SELECT 2;"], "\(items)")
        }
        for end in [mark, mark + "\r\n", mark + " \t\n"] {
            let items = try Self.items("SELECT 1 AS " + end)
            #expect(items.map(Server.scalars) == [Server.scalars("SELECT 1 AS " + mark)], "\(items)")
        }
    }

    // MARK: Arrays and definitions

    @Test("Names and JSON values go into an array's text as themselves, whatever joins their quotes and backslashes: catches an array that reads as another", arguments: PGJoiner.all)
    func arrays(joiner: PGJoiner) {
        let names = ["a" + joiner("\"") + "b", joiner("\\"), joiner("") + "c", "d" + joiner(""), "\\" + joiner("\""), "plain"]
        let expected = names.map(Server.scalars)
        #expect(PGValues.arrayElements(PGDumpFacts.arrayText(names))?.map { Server.scalars($0 ?? "\u{0}") } == expected)
        #expect(PGValues.arrayElements(PGImportArrayText.text(names.map(PGJSONValue.string)))?.map { Server.scalars($0 ?? "\u{0}") } == expected)
    }

    @Test("A column's sequence is read from its default, whatever joins its quotes: catches a serial column copied with its source's sequence", arguments: PGJoiner.all)
    func sequences(joiner: PGJoiner) {
        for name in ["it" + joiner("'") + "s", joiner("") + "x", "x" + joiner(""), joiner("'")] {
            let sequence = "\"" + name + "\""
            let found = PGTableDefinition.sequence(inDefault: "nextval('" + ScalarText.doubling("'", in: sequence) + "'::regclass)")
            #expect(found.map(Server.scalars) == Server.scalars(sequence), "\(found ?? "nil")")
        }
    }

    @Test("A column's collation is one name, quoted when it must be: catches one named en_US.utf8 read as a schema's, and a crafted one run as SQL", arguments: PGJoiner.all)
    func collations(joiner: PGJoiner) {
        func column(_ collation: String) -> String {
            PGTableDefinition.column(PGColumnInfo(name: "a", position: 1, type: PGTestTypes.text, collation: collation))
        }
        for name in ["en_US.utf8", "x.y; DROP TABLE t; --", "x\"y", "x" + joiner("\"") + "y, b text); DROP TABLE t; --"] {
            let sql = "CREATE TABLE t (" + column(name) + ")"
            #expect(Server.names(sql) == [Server.scalars(name)] && Server.statements(sql) == 1, "\(sql)")
        }
        #expect(column("C") == "a text COLLATE \"C\"" && column("german") == "a text COLLATE german")
    }

    @Test("A foreign key is pointed at another table by its own REFERENCES, not a column's name: catches the other table's name run as SQL", arguments: PGJoiner.all)
    func foreignKeys(joiner: PGJoiner) {
        let target = "s.\"P; DROP TABLE t; --\""
        for column in ["a REFERENCES b", "a\" REFERENCES b", "x" + joiner("\"") + " REFERENCES b", "REFERENCES"] {
            let key = "FOREIGN KEY (\"" + ScalarText.doubling("\"", in: column) + "\") "
            let rewritten = PGTableDefinition.foreignKey(key + "REFERENCES public.p(id) ON DELETE CASCADE", referencing: target)
            #expect(rewritten.map(Server.scalars) == Server.scalars(key + "REFERENCES " + target + "(id) ON DELETE CASCADE"), "\(rewritten ?? "nil")")
        }
        #expect(PGTableDefinition.foreignKey("CHECK (a > 0)", referencing: target) == nil)
    }
}
