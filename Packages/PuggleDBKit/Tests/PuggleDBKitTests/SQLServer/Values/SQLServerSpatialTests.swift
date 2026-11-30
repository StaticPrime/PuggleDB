import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server’s CLR types as text: geometry and geography as WKT (from the server’s own binary forms, version 1 and 2, with
/// curves), and hierarchyid as its path, both ways, with the server’s own bytes as test vectors.
@Suite("SQL Server spatial and hierarchyid values", .timeLimit(.minutes(1)))
struct SQLServerSpatialTests {
    private typealias V = SQLServerValueVectors

    /// Values the server made with STGeomFromText, its bytes and ToString(), led by `SRID=n;` when not the default.
    static let spatial: [(Bool, String, String)] = [
        (false, "00000000010C000000000000F03F0000000000000040", "POINT (1 2)"),
        (false, "00000000010D000000000000F03F00000000000000400000000000000840", "POINT (1 2 3)"),
        (false, "00000000010F000000000000F03F000000000000004000000000000008400000000000001040", "POINT (1 2 3 4)"),
        (false, "00000000010E000000000000F03F00000000000000400000000000001040", "POINT (1 2 NULL 4)"),
        (false, "000000000104000000000000000001000000FFFFFFFFFFFFFFFF01", "POINT EMPTY"),
        (false, "00000000011400000000000000000000000000000000000000000000F03F000000000000F03F", "LINESTRING (0 0, 1 1)"),
        (false, "0000000001040300000000000000000000000000000000000000000000000000F03F000000000000F03F0000000000000040000000000000000001000000010000000001000000FFFFFFFF0000000002", "LINESTRING (0 0, 1 1, 2 0)"),
        (false, "E61000000105030000000000000000000000000000000000F03F0000000000000840000000000000004000000000000010400000000000001440000000000000F03F0000000000000040000000000000F8FF01000000010000000001000000FFFFFFFF0000000002", "SRID=4326;LINESTRING (0 1 1, 3 2 2, 4 5)"),
        (false, "000000000104000000000000000001000000FFFFFFFFFFFFFFFF02", "LINESTRING EMPTY"),
        (false, "0000000001040A0000000000000000000000000000000000000000000000000008400000000000000000000000000000084000000000000008400000000000000000000000000000084000000000000000000000000000000000000000000000F03F000000000000F03F000000000000F03F0000000000000040000000000000004000000000000000400000000000000040000000000000F03F000000000000F03F000000000000F03F020000000200000000000500000001000000FFFFFFFF0000000003", "POLYGON ((0 0, 3 0, 3 3, 0 3, 0 0), (1 1, 1 2, 2 2, 2 1, 1 1))"),
        (false, "00000000010005000000000000000000000000000000000000000000000000000040000000000000004000000000000000400000000000000000000000000000000000000000000000400000000000000000000000000000000001000000020000000001000000FFFFFFFF0000000003", "POLYGON ((0 0, 2 2, 2 0, 0 2, 0 0))"),
        (false, "000000000104000000000000000001000000FFFFFFFFFFFFFFFF03", "POLYGON EMPTY"),
        (false, "00000000010402000000000000000000F03F000000000000004000000000000008400000000000001040020000000100000000010100000003000000FFFFFFFF0000000004000000000000000001000000000100000001", "MULTIPOINT ((1 2), (3 4))"),
        (false, "000000000104000000000000000001000000FFFFFFFFFFFFFFFF04", "MULTIPOINT EMPTY"),
        (false, "0000000001040400000000000000000000000000000000000000000000000000F03F000000000000F03F0000000000000040000000000000004000000000000008400000000000000840020000000100000000010200000003000000FFFFFFFF0000000005000000000000000002000000000100000002", "MULTILINESTRING ((0 0, 1 1), (2 2, 3 3))"),
        (false, "0000000001040800000000000000000000000000000000000000000000000000F03F0000000000000000000000000000F03F000000000000F03F0000000000000000000000000000000000000000000000400000000000000040000000000000084000000000000000400000000000000840000000000000084000000000000000400000000000000040020000000200000000020400000003000000FFFFFFFF0000000006000000000000000003000000000100000003", "MULTIPOLYGON (((0 0, 1 0, 1 1, 0 0)), ((2 2, 3 2, 3 3, 2 2)))"),
        (false, "0000000001040D0000000000000000001040000000000000000000000000000010400000000000000040000000000000144000000000000008400000000000000000000000000000000000000000000008400000000000000000000000000000084000000000000008400000000000000000000000000000084000000000000000000000000000000000000000000000F03F000000000000F03F000000000000F03F0000000000000040000000000000004000000000000000400000000000000040000000000000F03F000000000000F03F000000000000F03F04000000010000000001010000000203000000000800000004000000FFFFFFFF0000000007000000000000000001000000000100000002000000000200000003", "GEOMETRYCOLLECTION (POINT (4 0), LINESTRING (4 2, 5 3), POLYGON ((0 0, 3 0, 3 3, 0 3, 0 0), (1 1, 1 2, 2 2, 2 1, 1 1)))"),
        (false, "000000000104000000000000000001000000FFFFFFFFFFFFFFFF07", "GEOMETRYCOLLECTION EMPTY"),
        (false, "00000000010402000000000000000000F03F000000000000F03F00000000000000400000000000000040020000000100000000010100000007000000FFFFFFFF000000000700000000FFFFFFFF0100000000000000000402000000000000000100000000010000000704000000010000000100000000FFFFFFFF02", "GEOMETRYCOLLECTION (POINT EMPTY, MULTIPOINT ((1 1)), GEOMETRYCOLLECTION (POINT (2 2)), LINESTRING EMPTY)"),
        (false, "0000000002040300000000000000000000000000000000000000000000000000F03F000000000000F03F0000000000000040000000000000000001000000020000000001000000FFFFFFFF0000000008", "CIRCULARSTRING (0 0, 1 1, 2 0)"),
        (false, "0000000002040500000000000000000000000000000000000000000000000000F03F000000000000F03F000000000000004000000000000000000000000000000840000000000000F0BF0000000000001040000000000000000001000000020000000001000000FFFFFFFF0000000008", "CIRCULARSTRING (0 0, 1 1, 2 0, 3 -1, 4 0)"),
        (false, "000000000204000000000000000001000000FFFFFFFFFFFFFFFF08", "CIRCULARSTRING EMPTY"),
        (false, "0000000002040500000000000000000000000000000000000000000000000000F03F00000000000000000000000000000040000000000000F03F000000000000084000000000000000000000000000001040000000000000000001000000030000000001000000FFFFFFFF000000000903000000020302", "COMPOUNDCURVE ((0 0, 1 0), CIRCULARSTRING (1 0, 2 1, 3 0), (3 0, 4 0))"),
        (false, "0000000002040900000000000000000000000000000000000000000000000000F03F000000000000F03F0000000000000040000000000000000000000000000008400000000000000000000000000000104000000000000000000000000000001440000000000000F03F000000000000184000000000000000000000000000001C40000000000000F0BF0000000000002040000000000000000001000000030000000001000000FFFFFFFF0000000009050000000302000301", "COMPOUNDCURVE (CIRCULARSTRING (0 0, 1 1, 2 0), (2 0, 3 0, 4 0), CIRCULARSTRING (4 0, 5 1, 6 0, 7 -1, 8 0))"),
        (false, "00000000020405000000000000000000000000000000000000000000000000000040000000000000000000000000000000400000000000000040000000000000000000000000000000400000000000000000000000000000000001000000020000000001000000FFFFFFFF000000000A", "CURVEPOLYGON (CIRCULARSTRING (0 0, 2 0, 2 2, 0 2, 0 0))"),
        (false, "00000000020405000000000000000000000000000000000000000000000000000000000000000000004000000000000000400000000000000040000000000000F03F00000000000000000000000000000000000000000000000001000000030000000001000000FFFFFFFF000000000A03000000020003", "CURVEPOLYGON (COMPOUNDCURVE ((0 0, 0 2, 2 2), CIRCULARSTRING (2 2, 1 0, 0 0)))"),
        (false, "0000000002040A00000000000000000000000000000000000000000000000000244000000000000000000000000000002440000000000000244000000000000000000000000000002440000000000000000000000000000000000000000000000040000000000000004000000000000010400000000000000040000000000000104000000000000010400000000000000040000000000000104000000000000000400000000000000040020000000100000000020500000001000000FFFFFFFF000000000A", "CURVEPOLYGON ((0 0, 10 0, 10 10, 0 10, 0 0), CIRCULARSTRING (2 2, 4 2, 4 4, 2 4, 2 2))"),
        (false, "0000000002040400000000000000000000000000000000000000000000000000F03F000000000000F03F0000000000000040000000000000000000000000000014400000000000001440020000000200000000010300000003000000FFFFFFFF0000000007000000000000000008000000000100000001", "GEOMETRYCOLLECTION (CIRCULARSTRING (0 0, 1 1, 2 0), POINT (5 5))"),
        (false, "110F0000010C7593180456965EC017D9CEF753D34740", "SRID=3857;POINT (-122.349 47.651)"),
        (false, "00000000010C408CB5781DAF15449A9999999999B93F", "POINT (1E+20 0.1)"),
        (false, "00000000010C343333333333D33F000000000000F03F", "POINT (0.30000000000000004 1)"),
        (false, "00000000010C48AFBC9AF2D77A3E350F63BAB4697B43", "POINT (1E-07 1.2345678901234568E+17)"),
        (false, "00000000010C00000000000000000000000000001440", "POINT (0 5)"),
        (false, "00000000010C000000000000F03F0000000000000040", "POINT (1 2)"),
        (false, "000000000116000000000000F03F00000000000000400000000000001040000000000000144000000000000008400000000000001840", "LINESTRING (1 2 NULL 3, 4 5 NULL 6)"),
        (true, "E6100000010C17D9CEF753D347407593180456965EC0", "POINT (-122.349 47.651)"),
        (true, "E610000001148716D9CEF7D34740D7A3703D0A975EC08716D9CEF7D34740CBA145B6F3955EC0", "LINESTRING (-122.36 47.656, -122.343 47.656)"),
        (true, "E61000000104030000008716D9CEF7D34740D7A3703D0A975EC08716D9CEF7D34740CBA145B6F3955EC0CDCCCCCCCCCC47403333333333935EC001000000010000000001000000FFFFFFFF0000000002", "LINESTRING (-122.36 47.656, -122.343 47.656, -122.3 47.6)"),
        (true, "E6100000010405000000DD24068195D34740F4FDD478E9965EC0508D976E12D3474083C0CAA145965EC04E62105839D4474083C0CAA145965EC04E62105839D44740F4FDD478E9965EC0DD24068195D34740F4FDD478E9965EC001000000020000000001000000FFFFFFFF0000000003", "POLYGON ((-122.358 47.653, -122.348 47.649, -122.348 47.658, -122.358 47.658, -122.358 47.653))"),
        (true, "E61000000224000000000000000001000000FFFFFFFFFFFFFFFF0B", "FULLGLOBE"),
        (true, "E61000000224050000000000000000000000000000000000000000000000000000400000000000000000000000000000004000000000000000400000000000000000000000000000F03F0000000000000000000000000000000001000000030000000001000000FFFFFFFF000000000A03000000020003", "CURVEPOLYGON (COMPOUNDCURVE ((0 0, 0 2, 2 2), CIRCULARSTRING (2 2, 1 0, 0 0)))"),
        (true, "A2100000010C0000000000000040000000000000F03F", "SRID=4258;POINT (1 2)"),
        (true, "E6100000010D0000000000000040000000000000F03F0000000000000840", "POINT (1 2 3)"),
        (true, "E61000000104020000000000000000000040000000000000F03F00000000000010400000000000000840020000000100000000010100000003000000FFFFFFFF0000000004000000000000000001000000000100000001", "MULTIPOINT ((1 2), (3 4))"),
        (true, "E61000000104000000000000000001000000FFFFFFFFFFFFFFFF01", "POINT EMPTY"),
    ]

    /// Paths the server cast to hierarchyid, with its bytes.
    static let hierarchy: [(String, String)] = [
        ("", "/"),
        ("58", "/1/"),
        ("59FB0540", "/1/-2.18/"),
        ("48", "/0/"),
        ("78", "/3/"),
        ("84", "/4/"),
        ("9C", "/7/"),
        ("A2", "/8/"),
        ("BE", "/15/"),
        ("C110", "/16/"),
        ("DBF0", "/79/"),
        ("E00440", "/80/"),
        ("EEEFC0", "/1103/"),
        ("F00088", "/1104/"),
        ("F7DDF8", "/5199/"),
        ("F80000000220", "/5200/"),
        ("FBFFFFBF77E0", "/4294972495/"),
        ("FC00000000000110", "/4294972496/"),
        ("FFFFF7FFFFDFBBF0", "/281479271683151/"),
        ("3F80", "/-1/"),
        ("3880", "/-8/"),
        ("2DF8", "/-9/"),
        ("2088", "/-72/"),
        ("1BEEFC", "/-73/"),
        ("180044", "/-4168/"),
        ("17FFFFBF77E0", "/-4169/"),
        ("140000000220", "/-4294971464/"),
        ("13FFF7FFFFDFBBF0", "/-4294971465/"),
        ("1000000000000110", "/-281479271682120/"),
        ("639E", "/1.2.3/"),
        ("5B5F0C60", "/1/2/3/4/5/"),
        ("52D4D0", "/0.1/0.2/"),
        ("5AC0", "/1/1/"),
        ("62C0", "/1.1/"),
        ("68", "/2/"),
    ]

    // MARK: Spatial values

    @Test("Every spatial value the server made reads as the WKT the server writes, geography’s latitude and longitude swapped back: catches every map mirrored")
    func serverValues() throws {
        for (isGeography, hex, expected) in Self.spatial {
            #expect(try V.text(hex, isGeography ? .geography : .geometry) == expected, "\(expected)")
        }
    }

    @Test("A geography point stores latitude first and its WKT writes longitude first, as the server’s own example shows: catches POINT (4 0) read as POINT (0 4)")
    func geographyAxisOrder() throws {
        // GEOMETRYCOLLECTION (POINT (4 0), …) stores the point as latitude 0, longitude 4.
        let point = "E6100000010C" + V.hex(TDSBytes.littleEndian((0.0).bitPattern, count: 8)) + V.hex(TDSBytes.littleEndian((4.0).bitPattern, count: 8))
        #expect(try V.text(point, .geography) == "POINT (4 0)")
        #expect(try V.text(point, .geometry) == "SRID=4326;POINT (0 4)")
    }

    @Test("A null instance reads as NULL, and bytes that aren’t a spatial value show as hex rather than failing the row: catches a version 3 value crashing a result")
    func oddValues() throws {
        #expect(try V.text("FFFFFFFF", .geometry) == nil)
        #expect(try V.text("0000000003040000000000", .geometry) == "0x0000000003040000000000")
        #expect(try V.text("00000000010402000000", .geometry) == "0x00000000010402000000")
        #expect(try V.cut("00000000010C000000000000F03F0000000000000040", .geometry, limit: 5) == ("POINT", true))
        #expect(try V.cut("00000000010C000000000000F03F00", .geometry, limit: nil, truncated: true) == ("0x00000000010C000000000000F03F00", true))
    }

    @Test("A user’s CLR type shows as hex, and only SQL Server’s own types read as WKT or paths: catches a user type named geometry read as WKT")
    func userTypes() throws {
        let user = TDSTypeInfo(type: .udt, length: 100, udt: .init(database: "shop", schema: "dbo", typeName: "Money2", assemblyQualifiedName: "Shop.Money2, Shop"),
                               isPLP: true)
        #expect(try V.text("0102", user) == "0x0102")
        let impostor = TDSTypeInfo(type: .udt, length: 100, udt: .init(schema: "dbo", typeName: "geometry", assemblyQualifiedName: "Shop.Geometry, Shop"),
                                   isPLP: true)
        #expect(try V.text("00000000010C000000000000F03F0000000000000040", impostor) == "0x00000000010C000000000000F03F0000000000000040")
        let system = TDSTypeInfo(type: .udt, length: 0xFFFF,
                                 udt: .init(database: "shop", schema: "sys", typeName: "geography",
                                            assemblyQualifiedName: "Microsoft.SqlServer.Types.SqlGeography, Microsoft.SqlServer.Types, Version=11.0.0.0"),
                                 isPLP: true)
        #expect(try V.text("E6100000010C17D9CEF753D347407593180456965EC0", system) == "POINT (-122.349 47.651)")
    }

    @Test("WKT text splits into its SRID and shape, the type’s default SRID when it doesn’t say: catches SRID=3857 sent as part of the shape")
    func spatialParts() {
        #expect(SQLServerValueCodec.spatialParts(of: "SRID=3857;POINT (1 2)", isGeography: false) == (3857, "POINT (1 2)"))
        #expect(SQLServerValueCodec.spatialParts(of: " srid=4258; POINT (1 2) ", isGeography: true) == (4258, "POINT (1 2)"))
        #expect(SQLServerValueCodec.spatialParts(of: "POINT (1 2)", isGeography: true) == (4326, "POINT (1 2)"))
        #expect(SQLServerValueCodec.spatialParts(of: "POINT (1 2)", isGeography: false) == (0, "POINT (1 2)"))
    }

    @Test("Spatial edits go as WKT text for the server to read, and a value whose SRID text can’t carry is refused with a way out: catches SRID 3857 silently becoming 0")
    func spatialSending() throws {
        #expect(TDSTypeInfo.geography.sendable(for: .parameter) == .nvarchar(nil) && TDSTypeInfo.geometry.sendable(for: .bulkLoad) == .nvarchar(nil))
        let encoded = try SQLServerValueCodec.encode("SRID=4326;POINT (1 2)", as: .geography)
        #expect(V.data(of: encoded, as: .geography) == TDSText.utf16Bytes("POINT (1 2)"))
        do {
            _ = try SQLServerValueCodec.encode("SRID=3857;POINT (1 2)", as: .geometry)
            Issue.record("SRID 3857 was sent as text.")
        } catch {
            #expect(error.localizedDescription.contains("geometry::STGeomFromText(N'…', 3857)"))
        }
    }

    @Test("WKT is checked before an edit is sent: names, parentheses, numbers, enough points, closed rings and latitudes: catches an open ring sent to the server",
          arguments: [("POINT (1 2)", false, nil), ("point(1 2 3 4)", false, nil), ("POINT (1 2 NULL 4)", false, nil), ("POINT EMPTY", false, nil),
                      ("LINESTRING (0 0, 1 1)", false, nil), ("POLYGON ((0 0, 3 0, 3 3, 0 0))", false, nil), ("MULTIPOINT (1 2, (3 4), EMPTY)", false, nil),
                      ("GEOMETRYCOLLECTION (POINT (1 2), LINESTRING EMPTY)", false, nil), ("CURVEPOLYGON (CIRCULARSTRING (0 0, 2 0, 2 2, 0 2, 0 0))", false, nil),
                      ("COMPOUNDCURVE ((0 0, 1 0), CIRCULARSTRING (1 0, 2 1, 3 0))", false, nil), ("FULLGLOBE", true, nil), ("SRID=4258;POINT (1 2)", true, nil),
                      ("POINT (1)", false, "a number is missing"), ("LINESTRING (0 0)", false, "a LINESTRING needs at least 2 points"),
                      ("POLYGON ((0 0, 3 0, 3 3, 1 1))", false, "a polygon’s ring must end where it starts"),
                      ("POLYGON ((0 0, 3 0, 0 0))", false, "a polygon’s ring needs at least 4 points"), ("CIRCLE (0 0)", false, "“CIRCLE” isn’t a shape SQL Server knows"),
                      ("POINT (1 2", false, "a closing parenthesis is missing"), ("POINT (1 100)", true, "a latitude (the second number) must be between -90 and 90"),
                      ("POINT (1 2) x", false, "there’s more after the end of the shape"), ("FULLGLOBE", false, "FULLGLOBE is only for geography"),
                      ("CIRCULARSTRING (0 0, 1 1, 2 0, 3 3)", false, "a CIRCULARSTRING needs an odd number of points")])
    func wktChecks(_ text: String, _ isGeography: Bool, _ reason: String?) {
        let problem = TDSSpatial.problem(with: text, isGeography: isGeography)
        if let reason {
            #expect(problem == "That isn’t well-known text (WKT): \(reason). Write shapes like POINT (1 2) or POLYGON ((0 0, 4 0, 4 4, 0 0)).")
        } else {
            #expect(problem == nil)
        }
    }

    @Test("A geography SRID outside 4120–4999 is refused before it’s sent: catches SRID 3857 for geography")
    func geographySRIDs() {
        #expect(TDSSpatial.problem(with: "SRID=3857;POINT (1 2)", isGeography: true)?.hasPrefix("SRID 3857 isn’t one geography takes") == true)
        #expect(TDSSpatial.problem(with: "SRID=3857;POINT (1 2)", isGeography: false) == nil)
    }

    // MARK: hierarchyid

    @Test("Every path the server cast reads back from its bytes and writes the same bytes, across all thirteen ranges: catches a range’s fixed bits misplaced")
    func hierarchyPaths() throws {
        for (hex, path) in Self.hierarchy {
            #expect(try V.text(hex, .hierarchyid) == path, "\(path)")
            #expect(try V.hex(TDSHierarchyID.bytes(path).get()) == hex, "\(path)")
        }
    }

    @Test("hierarchyid goes to a parameter as its path and to a bulk load as its bytes: catches a path sent where the bulk load wants binary")
    func hierarchySending() throws {
        let parameter = try SQLServerValueCodec.encode("/1/-2.18/", as: .hierarchyid)
        #expect(V.data(of: parameter, as: .hierarchyid) == TDSText.utf16Bytes("/1/-2.18/"))
        let bulk = try SQLServerValueCodec.encode("/1/-2.18/", as: .hierarchyid, for: .bulkLoad)
        #expect(V.hex(bulk) == "040059FB0540")
        #expect(throws: SQLServerValueError.self) { try SQLServerValueCodec.encode("1/2", as: .hierarchyid) }
    }

    @Test("Paths that aren’t hierarchyids are refused with a sentence, numbers past the ranges included: catches /1//2/ sent to the server",
          arguments: ["1/2/", "/1//2/", "/a/", "/1", "/281479271683152/", "/281479271683151.1/", "//", "/+1/"])
    func badPaths(_ text: String) {
        #expect(throws: SQLServerValueError.self) { try TDSHierarchyID.bytes(text).get() }
    }

    @Test("Paths sort depth first as SQL Server sorts them: a node before its children, /1/1/ before /1.1/ before /2/: catches /10/ sorted before /2/")
    func hierarchyOrder() {
        let sorted = ["/", "/1/", "/1/1/", "/1/5/", "/1.1/", "/2/", "/10/"]
        for (index, path) in sorted.enumerated() {
            for later in sorted[(index + 1)...] { #expect(TDSHierarchyID.compare(path, later) == .orderedAscending, "\(path) \(later)") }
        }
        #expect(TDSHierarchyID.compare("/1/", "x") == nil)
    }

    @Test("Bytes that aren’t a path show as hex: catches a broken value shown as /")
    func badHierarchyBytes() throws {
        #expect(try V.text("FF", .hierarchyid) == "0xFF")
        #expect(try V.text("5801", .hierarchyid) == "0x5801")
    }
}
