import Foundation
import Testing
@testable import PuggleDBKit

/// Spatial values between MySQL’s internal format and WKT, in both directions. The bytes are what MySQL 8.0.46 and
/// 8.4.13 stored, and the WKT is what their `ST_AsText` wrote for them.
@Suite("MySQL spatial values", .timeLimit(.minutes(1)))
struct MySQLSpatialTests {
    private typealias V = MySQLValueVectors

    /// Stored bytes and their canonical text.
    static let stored: [(String, String)] = [
        ("000000000101000000000000000000F03F0000000000000040", "POINT(1 2)"),
        ("000000000101000000000000000000F83F00000000000002C0", "POINT(1.5 -2.25)"),
        ("E6100000010100000000000000000034400000000000002440", "SRID=4326;POINT(10 20)"),
        ("110F0000010100000000000000000024400000000000003440", "SRID=3857;POINT(10 20)"),
        ("0000000001020000000300000000000000000000000000000000000000000000000000F03F000000000000F03F00000000000000400000000000000040",
         "LINESTRING(0 0,1 1,2 2)"),
        ("0000000001030000000200000005000000000000000000000000000000000000000000000000002440000000000000000000000000000024400000000000002440"
            + "000000000000000000000000000024400000000000000000000000000000000005000000000000000000F03F000000000000F03F000000000000F03F0000000000000040"
            + "000000000000004000000000000000400000000000000040000000000000F03F000000000000F03F000000000000F03F",
         "POLYGON((0 0,10 0,10 10,0 10,0 0),(1 1,1 2,2 2,2 1,1 1))"),
        ("000000000104000000020000000101000000000000000000F03F000000000000F03F010100000000000000000000400000000000000040", "MULTIPOINT((1 1),(2 2))"),
        ("000000000107000000020000000101000000000000000000F03F000000000000F03F01020000000200000000000000000000000000000000000000000000000000F03F"
            + "000000000000F03F", "GEOMETRYCOLLECTION(POINT(1 1),LINESTRING(0 0,1 1))"),
        ("00000000010700000000000000", "GEOMETRYCOLLECTION EMPTY"),
    ]

    @Test("Stored spatial values read as ST_AsText writes them, with SRID= when the SRID isn’t 0: catches SRID 4326 shown longitude first, or the SRID lost",
          arguments: stored)
    func reads(_ hex: String, _ text: String) throws {
        #expect(try V.textRow(hex, V.column(.geometry, length: UInt32.max, flags: [.blob, .binary])) == text)
        #expect(try V.binaryRow(hex, V.column(.geometry)) == text)
    }

    @Test("Canonical text writes back to exactly the bytes MySQL stores: catches a spatial edit that moves a point or loses its SRID",
          arguments: stored)
    func writes(_ hex: String, _ text: String) throws {
        #expect(V.hex(try MySQLValueCodec.spatialBytes(of: text, spatialSystems: .builtIn)) == hex)
    }

    @Test("WKT reads in MySQL’s other spellings too: points in a MULTIPOINT without parentheses, GEOMCOLLECTION, any case and spacing: catches valid WKT refused")
    func spellings() throws {
        let multipoint = "000000000104000000020000000101000000000000000000F03F000000000000F03F010100000000000000000000400000000000000040"
        #expect(V.hex(try MySQLValueCodec.spatialBytes(of: "MULTIPOINT(1 1, 2 2)", spatialSystems: .builtIn)) == multipoint)
        #expect(V.hex(try MySQLValueCodec.spatialBytes(of: " multipoint ( ( 1 1 ) , ( 2 2 ) ) ", spatialSystems: .builtIn)) == multipoint)
        #expect(V.hex(try MySQLValueCodec.spatialBytes(of: "GeomCollection()", spatialSystems: .builtIn)) == "00000000010700000000000000")
        #expect(V.hex(try MySQLValueCodec.spatialBytes(of: "srid=0; POINT(1 2)", spatialSystems: .builtIn)) == "000000000101000000000000000000F03F0000000000000040")
        #expect(MySQLValueCodec.spatialParts(of: "SRID=4326;POINT(10 20)") == (4326, "POINT(10 20)"))
        #expect(MySQLValueCodec.spatialParts(of: "POINT(1 2)") == (0, "POINT(1 2)"))
        #expect(MySQLValueCodec.spatialParts(of: " SRID = 3857 ; POINT(1 2) ") == (3857, "POINT(1 2)"))
    }

    @Test("Coordinates are written as MySQL writes DOUBLEs: catches 0.30000000000000004 rounded, 1e20 written 1e+20, or -0 lost")
    func numbers() throws {
        func point(_ x: Double, _ y: Double) throws -> String? {
            try V.textRow("00000000" + "0101000000" + V.doubleHex(x) + V.doubleHex(y), V.column(.geometry))
        }
        #expect(try point(0.30000000000000004, 0.3333333333333333) == "POINT(0.30000000000000004 0.3333333333333333)")
        #expect(try point(1e20, 1e-20) == "POINT(1e20 1e-20)")
        #expect(try point(-0.0, 1.2345678901234568e17) == "POINT(-0 1.2345678901234568e17)")
        #expect(try point(1e15, 1e-5) == "POINT(1e15 0.00001)")
    }

    @Test("Big-endian WKB inside reads too, and bytes that aren’t a geometry read as hex: catches a stored value that fails the whole row")
    func otherBytes() throws {
        // A big-endian point: byte order 0, then the type and coordinates most significant byte first.
        #expect(try V.textRow("00000000" + "00" + "00000001" + "3FF0000000000000" + "4000000000000000", V.column(.geometry)) == "POINT(1 2)")
        #expect(try V.textRow("0000000001010000", V.column(.geometry)) == "0x0000000001010000")
        #expect(try V.textRow("000000000109000000", V.column(.geometry)) == "0x000000000109000000")
        #expect(try V.textRow("000000000101000000000000000000F03F0000000000000040FF", V.column(.geometry)) == "0x000000000101000000000000000000F03F0000000000000040FF")
        #expect(try V.textRow("0000000001020000000000FFFF", V.column(.geometry)) == "0x0000000001020000000000FFFF")
    }

    @Test("WKT MySQL wouldn’t read is refused with a sentence that says where: catches an open ring, a one-point line or a third coordinate sent to the server",
          arguments: ["POINT(1)", "POINT(1 2 3)", "POINT EMPTY", "LINESTRING(0 0)", "POLYGON((0 0,1 0,1 1))", "POLYGON((0 0,1 0,1 1,0 1))",
                      "CIRCLE(0 0, 1)", "POINT(1 2", "POINT(1 2) extra", "", "POINT(a b)", "MULTIPOINT EMPTY"])
    func refusals(_ text: String) {
        #expect(throws: MySQLValueError.self) { try MySQLValueCodec.spatialBytes(of: text, spatialSystems: .builtIn) }
        #expect(MySQLValueSemantics(server: nil).problem(with: text, for: V.type("geometry")) != nil)
    }

    @Test("Geographic coordinates must be real latitudes and longitudes, in the system’s axis order: catches latitude 100 sent to SRID 4326")
    func geographicRanges() throws {
        #expect(throws: MySQLValueError.self) { try MySQLValueCodec.spatialBytes(of: "SRID=4326;POINT(100 20)", spatialSystems: .builtIn) }
        #expect(throws: MySQLValueError.self) { try MySQLValueCodec.spatialBytes(of: "SRID=4326;POINT(10 -180)", spatialSystems: .builtIn) }
        #expect(throws: Never.self) { try MySQLValueCodec.spatialBytes(of: "SRID=4326;POINT(-90 180)", spatialSystems: .builtIn) }
        #expect(throws: Never.self) { try MySQLValueCodec.spatialBytes(of: "SRID=3857;POINT(100 20000)", spatialSystems: .builtIn) }
        // 7035 is geographic and longitude first, so its first coordinate is the longitude.
        #expect(throws: Never.self) { try MySQLValueCodec.spatialBytes(of: "SRID=7035;POINT(170 20)", spatialSystems: .builtIn) }
        #expect(throws: MySQLValueError.self) { try MySQLValueCodec.spatialBytes(of: "SRID=7035;POINT(20 170)", spatialSystems: .builtIn) }
        do {
            _ = try MySQLValueCodec.spatialBytes(of: "SRID=4326;POINT(100 20)", spatialSystems: .builtIn)
        } catch {
            #expect(error.localizedDescription == "Latitude 100 is out of range for SRID 4326: it must be from -90 to 90.")
        }
    }

    @Test("Axis order comes from MySQL’s own list of geographic systems: catches a projected system’s coordinates swapped")
    func axisOrder() {
        let own = MySQLSpatialSystems.builtIn
        #expect(own.isLatitudeFirst(4326) && own.isLatitudeFirst(4269) && own.isLatitudeFirst(3819) && own.isLatitudeFirst(9140))
        #expect(!own.isLatitudeFirst(0) && !own.isLatitudeFirst(3857) && !own.isLatitudeFirst(7035) && !own.isLatitudeFirst(4009))
        #expect(own.isGeographic(7035) && own.isGeographic(4326) && !own.isGeographic(3857))
        let count = MySQLSpatial.latitudeFirst.reduce(0) { $0 + $1.count }
        #expect(count == 537)
    }

    @Test("Geographic systems a server defines beyond MySQL’s own list are read as a session starts, latitude first when the first axis points north or south, and their points read and write that way: catches an administrator’s system whose coordinates are swapped when saved")
    func serversOwnSystems() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.spatialSystems = [["4326", "\"Lat\",NORTH"], ["4000001", "\"Lat\",NORTH"], ["4000002", "\"Lon\",EAST"], ["4000003", "\"Y\", SOUTH"]]
        }
        defer { server.stop() }
        let session = try await server.session()
        #expect(server.queries.contains(MySQLSpatial.systemsSQL))
        let systems = session.server.spatialSystems
        #expect(systems.isLatitudeFirst(4_000_001) && systems.isLatitudeFirst(4_000_003) && !systems.isLatitudeFirst(4_000_002))
        #expect(systems.isGeographic(4_000_002) && !systems.isGeographic(4_000_004) && systems.isLatitudeFirst(4326))
        #expect(systems.defined == [4_000_001: true, 4_000_002: false, 4_000_003: true] && !MySQLSpatialSystems.builtIn.isGeographic(4_000_001))
        // MySQL keeps longitude first: 20, then 10.
        func littleEndian(_ value: Double) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: value.bitPattern >> (8 * UInt64($0))) } }
        let bytes = try MySQLSpatial.bytes(of: "SRID=4000001;POINT(10 20)", systems: systems)
        #expect(bytes == [0x01, 0x09, 0x3D, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00] + littleEndian(20) + littleEndian(10))
        #expect(bytes.withUnsafeBytes { MySQLSpatial.canonicalText($0, systems: systems) } == "SRID=4000001;POINT(10 20)")
        #expect(throws: MySQLValueError.self) { try MySQLSpatial.bytes(of: "SRID=4000001;POINT(100 20)", systems: systems) }
        await session.disconnect()
    }

    @Test("Each session shows, sends and checks points by its own server’s systems when two open servers define one SRID differently: catches a point shown or saved with its latitude and longitude swapped, or a projected system’s point refused as a latitude, because the other server’s session started last")
    func systemsPerServer() async throws {
        // One point under SRID 4000001 and under 4000005 as MySQL keeps it: x 20 (a longitude), then y 10.
        let point = "0101000000" + V.doubleHex(20) + V.doubleHex(10)
        let stored = ["0x01093D00" + point, "0x05093D00" + point]
        let place = ScriptedMySQLColumn("place", type: .geometry, flags: [.blob, .binary], characterSetID: MySQLCharacterSet.binaryID,
                                        columnLength: 4_294_967_295)
        func start(_ systems: [[String?]]) async throws -> ScriptedMySQLServer {
            try await ScriptedMySQLServer.start { settings in
                settings.spatialSystems = systems
                settings.respond = { request in request.sql == "SELECT place FROM t" ? .rows(columns: [place], rows: stored.map { [$0] }) : .ok() }
            }
        }
        // 4000001 is geographic on both, latitude first on one and longitude first on the other; 4000005 is geographic
        // on the first and projected on the second (whose systems query leaves it out).
        let northFirst = try await start([["4000001", "\"Lat\",NORTH"], ["4000005", "\"Lat\",NORTH"]])
        defer { northFirst.stop() }
        let eastFirst = try await start([["4000001", "\"Lon\",EAST"]])
        defer { eastFirst.stop() }
        let first = try await northFirst.session()
        let second = try await eastFirst.session()
        let geometry = V.type("geometry")
        for (session, server, shown, sentX, sentY) in [(first, northFirst, ["SRID=4000001;POINT(10 20)", "SRID=4000005;POINT(10 20)"], 20.0, 10.0),
                                                       (second, eastFirst, ["SRID=4000001;POINT(20 10)", "SRID=4000005;POINT(20 10)"], 10.0, 20.0)] {
            let rows = try await session.execute("SELECT place FROM t", in: "").last(where: \.hasResultSet)?.rows
            #expect(rows?.map { $0[0] } == shown)
            _ = try await session.execute("INSERT INTO t VALUES (?)", parameters: [RelationalParameter(value: "SRID=4000001;POINT(10 20)", type: geometry)],
                                          in: "")
            let sent = server.requests.last { $0.sql == "INSERT INTO t VALUES (?)" }?.parameters
            #expect(sent == ["0x01093D000101000000" + V.doubleHex(sentX) + V.doubleHex(sentY)], "\(shown)")
        }
        let values = (first: first.dialect.values, second: second.dialect.values)
        #expect(values.first.problem(with: "SRID=4000001;POINT(100 20)", for: geometry) != nil)
        #expect(values.first.problem(with: "SRID=4000001;POINT(20 100)", for: geometry) == nil)
        #expect(values.second.problem(with: "SRID=4000001;POINT(100 20)", for: geometry) == nil)
        #expect(values.second.problem(with: "SRID=4000001;POINT(20 100)", for: geometry) != nil)
        #expect(values.first.problem(with: "SRID=4000005;POINT(100 20)", for: geometry) != nil)
        #expect(values.second.problem(with: "SRID=4000005;POINT(100 20)", for: geometry) == nil)
        await first.disconnect()
        await second.disconnect()
    }
}
