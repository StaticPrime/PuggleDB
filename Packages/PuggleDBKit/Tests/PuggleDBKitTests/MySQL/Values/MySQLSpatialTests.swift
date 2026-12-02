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
        #expect(V.hex(try MySQLValueCodec.spatialBytes(of: text)) == hex)
    }

    @Test("WKT reads in MySQL’s other spellings too: points in a MULTIPOINT without parentheses, GEOMCOLLECTION, any case and spacing: catches valid WKT refused")
    func spellings() throws {
        let multipoint = "000000000104000000020000000101000000000000000000F03F000000000000F03F010100000000000000000000400000000000000040"
        #expect(V.hex(try MySQLValueCodec.spatialBytes(of: "MULTIPOINT(1 1, 2 2)")) == multipoint)
        #expect(V.hex(try MySQLValueCodec.spatialBytes(of: " multipoint ( ( 1 1 ) , ( 2 2 ) ) ")) == multipoint)
        #expect(V.hex(try MySQLValueCodec.spatialBytes(of: "GeomCollection()")) == "00000000010700000000000000")
        #expect(V.hex(try MySQLValueCodec.spatialBytes(of: "srid=0; POINT(1 2)")) == "000000000101000000000000000000F03F0000000000000040")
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
        #expect(throws: MySQLValueError.self) { try MySQLValueCodec.spatialBytes(of: text) }
        #expect(MySQLValueSemantics(server: nil).problem(with: text, for: V.type("geometry")) != nil)
    }

    @Test("Geographic coordinates must be real latitudes and longitudes, in the system’s axis order: catches latitude 100 sent to SRID 4326")
    func geographicRanges() throws {
        #expect(throws: MySQLValueError.self) { try MySQLValueCodec.spatialBytes(of: "SRID=4326;POINT(100 20)") }
        #expect(throws: MySQLValueError.self) { try MySQLValueCodec.spatialBytes(of: "SRID=4326;POINT(10 -180)") }
        #expect(throws: Never.self) { try MySQLValueCodec.spatialBytes(of: "SRID=4326;POINT(-90 180)") }
        #expect(throws: Never.self) { try MySQLValueCodec.spatialBytes(of: "SRID=3857;POINT(100 20000)") }
        // 7035 is geographic and longitude first, so its first coordinate is the longitude.
        #expect(throws: Never.self) { try MySQLValueCodec.spatialBytes(of: "SRID=7035;POINT(170 20)") }
        #expect(throws: MySQLValueError.self) { try MySQLValueCodec.spatialBytes(of: "SRID=7035;POINT(20 170)") }
        do {
            _ = try MySQLValueCodec.spatialBytes(of: "SRID=4326;POINT(100 20)")
        } catch {
            #expect(error.localizedDescription == "Latitude 100 is out of range for SRID 4326: it must be from -90 to 90.")
        }
    }

    @Test("Axis order comes from MySQL’s own list of geographic systems: catches a projected system’s coordinates swapped")
    func axisOrder() {
        #expect(MySQLSpatial.isLatitudeFirst(4326) && MySQLSpatial.isLatitudeFirst(4269) && MySQLSpatial.isLatitudeFirst(3819) && MySQLSpatial.isLatitudeFirst(9140))
        #expect(!MySQLSpatial.isLatitudeFirst(0) && !MySQLSpatial.isLatitudeFirst(3857) && !MySQLSpatial.isLatitudeFirst(7035) && !MySQLSpatial.isLatitudeFirst(4009))
        #expect(MySQLSpatial.isGeographic(7035) && MySQLSpatial.isGeographic(4326) && !MySQLSpatial.isGeographic(3857))
        let count = MySQLSpatial.latitudeFirst.reduce(0) { $0 + $1.count }
        #expect(count == 537)
    }
}
