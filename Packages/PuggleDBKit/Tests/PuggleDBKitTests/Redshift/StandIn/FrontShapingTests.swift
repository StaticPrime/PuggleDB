import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// How the fronts reshape what the PostgreSQL server sends into what Redshift sends: type OIDs, the extended
/// RowDescription at protocol levels 1 to 3, VARBYTE's text, command tags, error fields and ParameterStatus messages.
@Suite("Redshift stand-in front: reshaping the server's messages")
struct RedshiftStandInFrontShapingTests {
    static let types = RedshiftStandInTypeMap(backendOIDs: ["super": 70_001, "varbyte": 70_002, "geometry": 70_003, "geography": 70_004,
                                                            "hllsketch": 70_005, "geometryhex": 70_006, "unrelated": 70_007])

    /// PostgreSQL's interval modifier: the fields in the upper half, the precision (0xFFFF for none) in the lower.
    static func intervalModifier(fields: [Int], precision: Int32 = 0xFFFF) -> Int32 {
        Int32(fields.reduce(0) { $0 | 1 << $1 }) << 16 | precision
    }

    static func field(_ name: String, type: UInt32, table: UInt32 = 0, column: Int16 = 0, modifier: Int32 = -1) -> RedshiftStandInFieldDescription {
        RedshiftStandInFieldDescription(name: name, tableOID: table, columnNumber: column, typeOID: type, typeSize: -1, typeModifier: modifier, format: 0)
    }

    static func shaper(level: Int, profile: RedshiftStandInConfiguration.ParameterStatusProfile = .standard,
                       facts: [RedshiftStandInColumnKey: RedshiftStandInColumnFacts] = [:], lookUps: RedshiftStandInLocked<[[RedshiftStandInColumnKey]]>? = nil)
        -> RedshiftStandInShaper {
        RedshiftStandInShaper(level: level, profile: profile, database: "dev", types: types) { keys in
            lookUps?.withLock { $0.append(keys.sorted { ($0.table, $0.column) < ($1.table, $1.column) }) }
            return facts.filter { keys.contains($0.key) }
        }
    }

    @Test("Redshift's OIDs replace the stand-in types' own: SUPER 4000, VARBYTE 6551, GEOMETRY 3000, GEOGRAPHY 3001, HLLSKETCH 2935; others pass, and Parse's types map back")
    func typeOIDs() {
        #expect(Self.types.redshiftOID(70_001) == 4000)
        #expect(Self.types.redshiftOID(70_002) == 6551)
        #expect(Self.types.redshiftOID(70_003) == 3000)
        #expect(Self.types.redshiftOID(70_004) == 3001)
        #expect(Self.types.redshiftOID(70_005) == 2935)
        #expect(Self.types.redshiftOID(70_006) == 3999)
        #expect(Self.types.redshiftOID(70_007) == 70_007)
        #expect(Self.types.redshiftOID(23) == 23)
        #expect(Self.types.backendOID(4000) == 70_001)
        #expect(Self.types.backendOID(6551) == 70_002)
        #expect(Self.types.backendOID(1188) == 1186)
        #expect(Self.types.backendOID(1190) == 1186)
        #expect(Self.types.backendOID(25) == 25)
        #expect(Self.types.hexPrefixed == [70_002])
        #expect(RedshiftStandInTypeMap().redshiftOID(70_001) == 70_001)
    }

    @Test("An interval limited to years and months is 1188, one limited to days through seconds 1190, and a plain or mixed one stays 1186")
    func intervalOIDs() {
        let map = Self.types
        // MONTH is bit 1, YEAR 2, DAY 3, HOUR 10, MINUTE 11, SECOND 12.
        #expect(map.redshiftOID(1186, typeModifier: Self.intervalModifier(fields: [2, 1])) == 1188)
        #expect(map.redshiftOID(1186, typeModifier: Self.intervalModifier(fields: [2])) == 1188)
        #expect(map.redshiftOID(1186, typeModifier: Self.intervalModifier(fields: [1])) == 1188)
        #expect(map.redshiftOID(1186, typeModifier: Self.intervalModifier(fields: [3, 10, 11, 12])) == 1190)
        #expect(map.redshiftOID(1186, typeModifier: Self.intervalModifier(fields: [3, 10, 11, 12], precision: 3)) == 1190)
        #expect(map.redshiftOID(1186, typeModifier: Self.intervalModifier(fields: [10, 11])) == 1190)
        #expect(map.redshiftOID(1186, typeModifier: Self.intervalModifier(fields: [3])) == 1190)
        #expect(map.redshiftOID(1186) == 1186)
        #expect(map.redshiftOID(1186, typeModifier: 0x7FFF << 16 | 0xFFFF) == 1186)
        #expect(map.redshiftOID(1186, typeModifier: Self.intervalModifier(fields: [2, 3])) == 1186)
        #expect(map.redshiftOID(23, typeModifier: Self.intervalModifier(fields: [2, 1])) == 23)
    }

    @Test("RowDescription: level 0 has PostgreSQL's seven fields; levels 1 and 2 add the names and flags without case-sensitive; level 3 keeps it")
    func extendedRowDescriptionLayout() throws {
        var field = Self.field("id", type: 23, table: 16_400, column: 1)
        field.schemaName = "public"
        field.tableName = "sales"
        field.columnName = "id"
        field.catalogName = "dev"
        let flags = RedshiftStandInFieldDescription.Flag.self
        field.flags = flags.notNull | flags.caseSensitive | flags.autoIncrement | flags.searchable

        let plain = try RedshiftStandInTestColumn.read(RedshiftStandInWire.rowDescription([field], level: 0), level: 0)
        #expect(plain == [RedshiftStandInTestColumn(name: "id", tableOID: 16_400, columnNumber: 1, typeOID: 23, typeSize: -1, typeModifier: -1, format: 0)])
        for level in 1...2 {
            let columns = try RedshiftStandInTestColumn.read(RedshiftStandInWire.rowDescription([field], level: level), level: level)
            #expect(columns.first?.schemaName == "public" && columns.first?.tableName == "sales" && columns.first?.columnName == "id")
            #expect(columns.first?.catalogName == "dev")
            #expect(columns.first?.flags == 0x1011)
        }
        let full = try RedshiftStandInTestColumn.read(RedshiftStandInWire.rowDescription([field], level: 3), level: 3)
        #expect(full.first?.flags == 0x1013)
        #expect(flags.notNull == 0x0001 && flags.caseSensitive == 0x0002 && flags.autoIncrement == 0x0010 && flags.readOnly == 0x0100
            && flags.searchable == 0x1000)
    }

    @Test("At level 1 and above a table's columns carry their schema, table, column and database names and flags from the catalogs, looked up once; computed columns only the searchable flag")
    func columnMetadata() async throws {
        let key = RedshiftStandInColumnKey(table: 16_400, column: 1)
        let other = RedshiftStandInColumnKey(table: 16_400, column: 2)
        let facts = [
            key: RedshiftStandInColumnFacts(schema: "public", table: "sales", column: "id", isNotNull: true, isAutoIncrement: true, isCaseSensitive: false),
            other: RedshiftStandInColumnFacts(schema: "public", table: "sales", column: "note", isNotNull: false, isAutoIncrement: false, isCaseSensitive: true),
        ]
        let lookUps = RedshiftStandInLocked<[[RedshiftStandInColumnKey]]>([])
        let shaper = Self.shaper(level: 3, facts: facts, lookUps: lookUps)
        let body = RedshiftStandInWire.rowDescription([Self.field("id", type: 23, table: 16_400, column: 1), Self.field("note", type: 25, table: 16_400, column: 2),
                                                       Self.field("total", type: 70_001)], level: 0).body
        let columns = try RedshiftStandInTestColumn.read(try await shaper.rowDescription(body).message, level: 3)
        #expect(columns.map(\.schemaName) == ["public", "public", ""])
        #expect(columns.map(\.tableName) == ["sales", "sales", ""])
        #expect(columns.map(\.columnName) == ["id", "note", ""])
        #expect(columns.map(\.catalogName) == ["dev", "dev", ""])
        #expect(columns.map(\.flags) == [0x1011, 0x1002, 0x1000])
        #expect(columns.map(\.typeOID) == [23, 25, 4000])
        _ = try await shaper.rowDescription(body)
        #expect(lookUps.withLock { $0 } == [[key, other]])
        shaper.forgetColumns()
        _ = try await shaper.rowDescription(body)
        #expect(lookUps.withLock { $0.count } == 2)

        let level0 = Self.shaper(level: 0, facts: facts, lookUps: lookUps)
        let plain = try RedshiftStandInTestColumn.read(try await level0.rowDescription(body).message, level: 0)
        #expect(plain.map(\.typeOID) == [23, 25, 4000])
        #expect(lookUps.withLock { $0.count } == 2)
    }

    @Test("VARBYTE text values lose PostgreSQL's leading \\x, other columns and binary results keep theirs")
    func varbyteText() async throws {
        let shaper = Self.shaper(level: 0)
        var binary = Self.field("raw", type: 70_002)
        binary.format = 1
        let body = RedshiftStandInWire.rowDescription([Self.field("bytes", type: 70_002), Self.field("text", type: 25), binary], level: 0).body
        let columns = try await shaper.rowDescription(body)
        #expect(columns.stripsHexPrefix == [true, false, false])
        let row = RedshiftStandInWire.dataRow([Array("\\x6869".utf8), Array("\\x6869".utf8), Array("\\x00".utf8)])
        #expect(shaper.dataRow(row, columns: columns.stripsHexPrefix).values == ["6869", "\\x6869", "\\x00"])
        let nulls = RedshiftStandInWire.dataRow([nil, nil, nil])
        #expect(shaper.dataRow(nulls, columns: columns.stripsHexPrefix) == nulls)
        #expect(shaper.columnsWithoutMetadata(body).stripsHexPrefix == [true, false, false])
    }

    @Test("Command tags lose the row counts of SELECT, FETCH and COPY and keep the others'; statements that change tables drop the known columns")
    func commandTags() {
        let shaper = Self.shaper(level: 0)
        /// The tag the client gets, and "keeps" when the known columns still hold after it.
        func tag(_ text: String) -> String {
            let (message, keeps) = shaper.commandComplete(RedshiftStandInWire.commandComplete(text))
            return (message.tag ?? "") + (keeps ? " (keeps)" : "")
        }
        #expect(tag("SELECT 12") == "SELECT (keeps)")
        #expect(tag("FETCH 3") == "FETCH (keeps)")
        #expect(tag("COPY 10") == "COPY (keeps)")
        #expect(tag("INSERT 0 5") == "INSERT 0 5 (keeps)")
        #expect(tag("UPDATE 3") == "UPDATE 3 (keeps)")
        #expect(tag("DELETE 2") == "DELETE 2 (keeps)")
        #expect(tag("SELECT") == "SELECT (keeps)")
        #expect(tag("CREATE TABLE") == "CREATE TABLE")
        #expect(tag("ALTER TABLE") == "ALTER TABLE")
        #expect(tag("DROP TABLE") == "DROP TABLE")
        #expect(RedshiftStandInShaper.command(of: "INSERT 0 5") == "INSERT")
        #expect(RedshiftStandInShaper.command(of: "CREATE TABLE") == "CREATE TABLE")
    }

    @Test("Errors and notices keep only the fields PostgreSQL 8.0 had, in their order")
    func noticeFields() throws {
        let notice = RedshiftStandInWireNotice(fields: [
            (UInt8(ascii: "S"), "ERROR"), (UInt8(ascii: "V"), "ERROR"), (UInt8(ascii: "C"), "23505"), (UInt8(ascii: "M"), "duplicate key"),
            (UInt8(ascii: "D"), "Key (id)=(1) already exists."), (UInt8(ascii: "s"), "public"), (UInt8(ascii: "t"), "sales"), (UInt8(ascii: "n"), "sales_pkey"),
            (UInt8(ascii: "c"), "id"), (UInt8(ascii: "d"), "int4"), (UInt8(ascii: "H"), "hint"), (UInt8(ascii: "P"), "8"), (UInt8(ascii: "p"), "3"),
            (UInt8(ascii: "q"), "q"), (UInt8(ascii: "W"), "context"), (UInt8(ascii: "F"), "nbtinsert.c"), (UInt8(ascii: "L"), "666"), (UInt8(ascii: "R"), "_bt_check_unique"),
        ])
        let shaped = try #require(RedshiftStandInShaper.notice(RedshiftStandInWire.error(notice)).notice)
        #expect(String(decoding: shaped.fields.map { $0.code }, as: UTF8.self) == "SCMDHPpqWFLR")
        #expect(shaped.value("M") == "duplicate key")
        #expect(RedshiftStandInShaper.notice(RedshiftStandInWire.notice(notice)).kind == "N")
    }

    @Test("After a sign-in the standard profile reports Redshift's parameters in its order, with server_protocol_version when a level was agreed; the minimal profile three")
    func greetings() {
        func parameters(_ messages: [RedshiftStandInWireMessage]) -> [String] {
            messages.map { message in
                var reader = RedshiftStandInWireReader(message.body)
                return ((try? reader.string()) ?? "") + "=" + ((try? reader.string()) ?? "")
            }
        }
        let server = ["DateStyle": "ISO, MDY", "TimeZone": "UTC", "is_superuser": "off", "session_authorization": "puggle", "server_version": "17.2"]
        #expect(parameters(RedshiftStandInShaper.greeting(profile: .standard, server: server, user: "puggle", protocolLevel: 2)) == [
            "client_encoding=UNICODE", "DateStyle=ISO, MDY", "integer_datetimes=on", "is_superuser=off", "server_encoding=UNICODE", "server_version=8.0.2",
            "session_authorization=puggle", "TimeZone=UTC", "server_protocol_version=2", "datashare_enabled=off", "external_database=off",
        ])
        #expect(!parameters(RedshiftStandInShaper.greeting(profile: .standard, server: server, user: "puggle", protocolLevel: nil))
            .contains { $0.hasPrefix("server_protocol_version") })
        #expect(parameters(RedshiftStandInShaper.greeting(profile: .standard, server: [:], user: "aad:alice@puggledb.test", protocolLevel: 0)).contains(
            "session_authorization=aad:alice@puggledb.test"))
        #expect(parameters(RedshiftStandInShaper.greeting(profile: .minimal, server: server, user: "puggle", protocolLevel: 3)) == [
            "server_version=8.0.2", "client_encoding=UNICODE", "DateStyle=ISO, MDY",
        ])
    }

    @Test("ParameterStatus during a session: DateStyle and client_encoding (as UNICODE) always pass; the standard profile passes Redshift's others; PostgreSQL's own never do")
    func sessionParameterStatus() {
        func passed(_ shaper: RedshiftStandInShaper, _ name: String, _ value: String) -> String? {
            shaper.parameterStatus(RedshiftStandInWire.parameterStatus(name, value)).map { message in
                var reader = RedshiftStandInWireReader(message.body)
                return ((try? reader.string()) ?? "") + "=" + ((try? reader.string()) ?? "")
            }
        }
        let standard = Self.shaper(level: 0)
        let minimal = Self.shaper(level: 0, profile: .minimal)
        #expect(passed(standard, "DateStyle", "ISO, DMY") == "DateStyle=ISO, DMY")
        #expect(passed(minimal, "DateStyle", "ISO, DMY") == "DateStyle=ISO, DMY")
        #expect(passed(standard, "client_encoding", "UTF8") == "client_encoding=UNICODE")
        #expect(passed(minimal, "client_encoding", "UTF8") == "client_encoding=UNICODE")
        #expect(passed(standard, "TimeZone", "Europe/Paris") == "TimeZone=Europe/Paris")
        #expect(passed(minimal, "TimeZone", "Europe/Paris") == nil)
        #expect(passed(standard, "session_authorization", "puggle_limited") == "session_authorization=puggle_limited")
        #expect(passed(standard, "server_encoding", "UTF8") == "server_encoding=UNICODE")
        for name in ["application_name", "IntervalStyle", "standard_conforming_strings", "in_hot_standby", "default_transaction_read_only", "search_path"] {
            #expect(passed(standard, name, "x") == nil, "\(name) passed")
        }
        #expect(RedshiftStandInShaper.encodingName("utf-8") == "UNICODE")
        #expect(RedshiftStandInShaper.encodingName("LATIN1") == "LATIN1")
    }

    @Test("Parse's parameter types named by Redshift's OIDs reach the server as its own, and ParameterDescription goes back as Redshift's")
    func parameterTypes() throws {
        let shaper = Self.shaper(level: 0)
        let parse = shaper.parse(RedshiftStandInWire.parse(name: "s1", sql: "SELECT $1, $2, $3", parameterTypes: [4000, 1190, 23]))
        var reader = RedshiftStandInWireReader(parse.body)
        #expect(try reader.string() == "s1")
        #expect(try reader.string() == "SELECT $1, $2, $3")
        #expect(try reader.int16() == 3)
        #expect([try reader.uint32(), try reader.uint32(), try reader.uint32()] == [70_001, 1186, 23])
        let untyped = RedshiftStandInWire.parse(name: "", sql: "SELECT 1", parameterTypes: [])
        #expect(shaper.parse(untyped) == untyped)

        let description = shaper.parameterDescription(RedshiftStandInWire.parameterDescription([70_002, 25]))
        var types = RedshiftStandInWireReader(description.body)
        #expect(try types.int16() == 2)
        #expect([try types.uint32(), try types.uint32()] == [6551, 25])
    }
}
