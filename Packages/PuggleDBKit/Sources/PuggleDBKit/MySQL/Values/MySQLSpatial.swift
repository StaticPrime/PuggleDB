import Foundation

/// MySQL’s spatial values: the internal format a column stores (a 4-byte little-endian SRID, then WKB) as WKT the way
/// `ST_AsText` writes it, and WKT back to the internal format.
///
/// The text is `POINT(1 2)`, `LINESTRING(0 0,1 1)`, `MULTIPOINT((1 1),(2 2))`, `GEOMETRYCOLLECTION EMPTY`, led by
/// `SRID=n;` when the SRID isn’t 0. MySQL keeps geographic coordinates longitude first, but writes and reads WKT in
/// the spatial reference system’s own axis order, which is latitude first for nearly every geographic system
/// (`SRID=4326;POINT(10 20)` is latitude 10, longitude 20), so PuggleDB swaps the two for those systems as MySQL does:
/// MySQL’s own, and the ones the value’s own server defines besides (`MySQLSpatialSystems`).
enum MySQLSpatial {
    // MARK: Spatial reference systems

    /// The geographic spatial reference systems whose axis order is latitude first: every one MySQL 8.4.13 defines
    /// except 7035, 7037, 7039, 7041, 7084, 7086, 7133 and 8902 (MySQL 8.0.46 defines a subset of the same ones).
    static let latitudeFirst: [ClosedRange<UInt32>] = {
        let list = """
        3819 3821 3824 3889 3906 4001-4008 4010-4016 4018-4025 4027-4034 4036 4041-4047 4052-4054 4075 4081 4120-4124 4127-4139
        4141-4171 4173-4176 4178-4184 4188-4216 4218-4225 4227 4229-4232 4236-4259 4261-4263 4265-4267 4269-4286 4288-4289 4292-4293
        4295 4297-4304 4306-4316 4318-4319 4322 4324 4326 4463 4470 4475 4483 4490 4555 4558 4600-4630 4632-4633 4636-4639 4641-4644
        4646 4657-4680 4682-4684 4686-4730 4732-4765 4801-4811 4813-4818 4820-4821 4823-4824 4901 4903-4904 5013 5132 5228-5229 5233
        5246 5252 5264 5324 5340 5354 5360 5365 5371 5373 5381 5393 5451 5464 5467 5489 5524 5527 5546 5561 5593 5681 5886 6135 6207
        6311 6318 6322 6325 6365 6668 6706 6783 6881-6883 6892 6894 6983 6990 7073 7136 7139 7373 7683 7686 7798 7844 7881 7886
        8042-8043 8086 8232 8237 8240 8246 8249 8252 8255 8351 8427-8428 8431 8449 8545 8685 8818 8860 8888 8900 8907 8972-9000 9003
        9006 9009 9012 9014 9017 9019 9053-9057 9059-9069 9140
        """
        return list.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { item in
            let bounds = item.split(separator: "-").compactMap { UInt32($0) }
            return bounds.first.map { $0...(bounds.last ?? $0) }
        }
    }()

    /// The geographic spatial reference systems whose axis order is longitude first.
    static let longitudeFirst: Set<UInt32> = [7035, 7037, 7039, 7041, 7084, 7086, 7133, 8902]

    /// The server’s geographic systems, each one’s SRID and its first axis (`"Lat",NORTH`), read as a session starts.
    static let systemsSQL = """
        SELECT SRS_ID, SUBSTRING_INDEX(SUBSTRING_INDEX(SUBSTRING_INDEX(DEFINITION, 'AXIS[', 2), 'AXIS[', -1), ']', 1) \
        FROM INFORMATION_SCHEMA.ST_SPATIAL_REFERENCE_SYSTEMS WHERE DEFINITION LIKE 'GEOGCS%'
        """

    /// The server’s geographic systems beyond MySQL’s own list, each latitude first when its first axis points north or
    /// south; MySQL’s own alone when the server doesn’t say.
    static func systems(on connection: MySQLClientConnection, timeout: Duration?) async -> MySQLSpatialSystems {
        // MariaDB has no such table: it keeps every point as written, x first, whatever its SRID.
        if connection.greeting.isMariaDB { return .mariaDB }
        let options = RelationalExecuteOptions(timeout: timeout)
        guard let result = try? await connection.runInternal(systemsSQL, options: options).last(where: \.hasResultSet) else { return .builtIn }
        var found: [UInt32: Bool] = [:]
        for row in result.rows where row.count >= 2 {
            guard let srid = row[0].flatMap({ UInt32($0) }), srid != 0, !isListedGeographic(srid), let axis = row[1] else { continue }
            let direction = axis.split(separator: ",").last?.trimmingCharacters(in: .whitespaces).uppercased()
            found[srid] = direction == "NORTH" || direction == "SOUTH"
        }
        return MySQLSpatialSystems(defined: found)
    }

    /// Whether an SRID is on MySQL’s own list of latitude-first systems.
    static func isListedLatitudeFirst(_ srid: UInt32) -> Bool {
        var low = 0
        var high = latitudeFirst.count - 1
        while low <= high {
            let middle = (low + high) / 2
            let range = latitudeFirst[middle]
            if range.contains(srid) { return true }
            if srid < range.lowerBound { high = middle - 1 } else { low = middle + 1 }
        }
        return false
    }

    /// Whether an SRID is on MySQL’s own list of geographic systems.
    static func isListedGeographic(_ srid: UInt32) -> Bool {
        longitudeFirst.contains(srid) || isListedLatitudeFirst(srid)
    }

    // MARK: Reading

    /// A spatial value’s canonical text in the axis order of its server’s `systems`, cut at `limit` characters; bytes that
    /// aren’t a spatial value read as hex.
    static func text(_ bytes: UnsafeRawBufferPointer, limit: Int?, systems: MySQLSpatialSystems) -> (text: String, isTruncated: Bool) {
        guard let text = canonicalText(bytes, systems: systems) else { return MySQLHex.text(bytes, limit: limit) }
        return MySQLText.cut(text, at: limit)
    }

    /// The canonical text of a value in the internal format, in the axis order of its server’s `systems`; nil for bytes
    /// that aren’t one.
    static func canonicalText(_ bytes: UnsafeRawBufferPointer, systems: MySQLSpatialSystems) -> String? {
        guard bytes.count >= 9 else { return nil }
        let srid = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
        var reader = WKBReader(bytes: bytes, offset: 4, swapsAxes: systems.isLatitudeFirst(srid))
        guard let wkt = reader.geometry(depth: 0), reader.offset == bytes.count else { return nil }
        return srid == 0 ? wkt : "SRID=\(srid);" + wkt
    }

    /// Reads WKB into WKT.
    private struct WKBReader {
        /// The value’s bytes, SRID first.
        let bytes: UnsafeRawBufferPointer
        /// Where the next part starts.
        var offset: Int
        /// Whether WKT writes the second coordinate first (a latitude-first geographic system).
        let swapsAxes: Bool

        /// The next geometry’s WKT (of `expected` type when given); nil when the bytes don’t read.
        mutating func geometry(depth: Int, expected: UInt32? = nil) -> String? {
            guard depth < 32, offset + 5 <= bytes.count, bytes[offset] <= 1 else { return nil }
            let littleEndian = bytes[offset] == 1
            offset += 1
            guard let type = number(littleEndian), expected == nil || type == expected else { return nil }
            switch type {
            case 1:
                return point(littleEndian).map { "POINT(\($0))" }
            case 2:
                return points(littleEndian).map { $0.isEmpty ? "LINESTRING EMPTY" : "LINESTRING(\($0))" }
            case 3:
                return rings(littleEndian).map { $0.isEmpty ? "POLYGON EMPTY" : "POLYGON\($0)" }
            case 4:
                return members(littleEndian, depth: depth, type: 1, name: "MULTIPOINT") { "(" + $0.dropFirst(6).dropLast() + ")" }
            case 5:
                return members(littleEndian, depth: depth, type: 2, name: "MULTILINESTRING") { String($0.dropFirst(10)) }
            case 6:
                return members(littleEndian, depth: depth, type: 3, name: "MULTIPOLYGON") { String($0.dropFirst(7)) }
            case 7:
                return members(littleEndian, depth: depth, type: nil, name: "GEOMETRYCOLLECTION") { $0 }
            default:
                return nil
            }
        }

        /// A count or type: 4 bytes in the geometry’s byte order.
        private mutating func number(_ littleEndian: Bool) -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            var value: UInt32 = 0
            for index in 0..<4 {
                let byte = UInt32(bytes[offset + (littleEndian ? index : 3 - index)])
                value |= byte << (8 * UInt32(index))
            }
            offset += 4
            return value
        }

        /// A coordinate: 8 bytes in the geometry’s byte order.
        private mutating func coordinate(_ littleEndian: Bool) -> Double? {
            guard offset + 8 <= bytes.count else { return nil }
            var raw: UInt64 = 0
            for index in 0..<8 {
                let byte = UInt64(bytes[offset + (littleEndian ? index : 7 - index)])
                raw |= byte << (8 * UInt64(index))
            }
            offset += 8
            return Double(bitPattern: raw)
        }

        /// A point’s two coordinates as WKT writes them, in the system’s axis order.
        private mutating func point(_ littleEndian: Bool) -> String? {
            guard let x = coordinate(littleEndian), let y = coordinate(littleEndian) else { return nil }
            let (first, second) = swapsAxes ? (y, x) : (x, y)
            return MySQLNumberText.text(first) + " " + MySQLNumberText.text(second)
        }

        /// A count of points, then the points, joined with commas.
        private mutating func points(_ littleEndian: Bool) -> String? {
            guard let count = number(littleEndian), Int(count) <= (bytes.count - offset) / 16 else { return nil }
            var parts: [String] = []
            parts.reserveCapacity(Int(count))
            for _ in 0..<count {
                guard let point = point(littleEndian) else { return nil }
                parts.append(point)
            }
            return parts.joined(separator: ",")
        }

        /// A count of rings, then the rings: `((…),(…))`, or "" when there are none.
        private mutating func rings(_ littleEndian: Bool) -> String? {
            guard let count = number(littleEndian), Int(count) <= (bytes.count - offset) / 4 else { return nil }
            var parts: [String] = []
            for _ in 0..<count {
                guard let ring = points(littleEndian) else { return nil }
                parts.append("(" + ring + ")")
            }
            return parts.isEmpty ? "" : "(" + parts.joined(separator: ",") + ")"
        }

        /// A count of whole geometries, each written by `body` from its own WKT, inside `NAME(…)`; `NAME EMPTY` when
        /// there are none.
        private mutating func members(_ littleEndian: Bool, depth: Int, type: UInt32?, name: String, body: (String) -> String) -> String? {
            guard let count = number(littleEndian), Int(count) <= (bytes.count - offset) / 9 else { return nil }
            if count == 0 { return name + " EMPTY" }
            var parts: [String] = []
            for _ in 0..<count {
                guard let member = geometry(depth: depth + 1, expected: type) else { return nil }
                parts.append(body(member))
            }
            return name + "(" + parts.joined(separator: ",") + ")"
        }
    }

    // MARK: Writing

    /// The SRID and the WKT of canonical text: `SRID=4326;POINT(10 20)` is (4326, `POINT(10 20)`), and text without
    /// the prefix has SRID 0.
    static func parts(of text: String) -> (srid: UInt32, wkt: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.prefix(4).lowercased() == "srid", let separator = trimmed.firstIndex(of: ";") else { return (0, trimmed) }
        let head = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 4)..<separator].trimmingCharacters(in: .whitespaces)
        guard head.hasPrefix("="), let srid = UInt32(head.dropFirst().trimmingCharacters(in: .whitespaces)) else { return (0, trimmed) }
        return (srid, trimmed[trimmed.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The internal format of a spatial value’s canonical text, as a column stores it, read in the axis order of the
    /// `systems` of the server it goes to; throws a sentence for text that isn’t WKT MySQL reads, or coordinates a
    /// geographic system doesn’t allow.
    static func bytes(of text: String, systems: MySQLSpatialSystems) throws -> [UInt8] {
        let (srid, wkt) = parts(of: text)
        var parser = WKTParser(text: wkt, srid: srid, systems: systems)
        var output = (0..<4).map { UInt8(truncatingIfNeeded: srid >> (8 * $0)) }
        try parser.geometry(into: &output, depth: 0)
        try parser.end()
        return output
    }

    /// Reads WKT and writes WKB (little-endian), in MySQL’s storage order.
    private struct WKTParser {
        /// The WKT’s bytes.
        let characters: [UInt8]
        /// The SRID the WKT is in, which says its axis order and whether its coordinates are degrees.
        let srid: UInt32
        /// The systems of the server the value goes to, which say what the SRID is there.
        let systems: MySQLSpatialSystems
        /// Where reading is.
        var index = 0

        /// A parser for WKT in a spatial reference system, as a server’s `systems` define it.
        init(text: String, srid: UInt32, systems: MySQLSpatialSystems) {
            characters = Array(text.utf8)
            self.srid = srid
            self.systems = systems
        }

        /// Throws unless only spaces are left.
        mutating func end() throws {
            skipSpaces()
            guard index == characters.count else { throw problem("there’s more after the end of the geometry") }
        }

        /// One geometry, written to `output`.
        mutating func geometry(into output: inout [UInt8], depth: Int) throws {
            guard depth < 32 else { throw problem("collections nest too deeply") }
            let word = self.word()
            switch word {
            case "POINT":
                try open()
                header(1, into: &output)
                try point(into: &output)
                try close()
            case "LINESTRING":
                header(2, into: &output)
                try lineString(into: &output)
            case "POLYGON":
                header(3, into: &output)
                try polygon(into: &output)
            case "MULTIPOINT":
                header(4, into: &output)
                try list(into: &output) { parser, output in
                    parser.header(1, into: &output)
                    if parser.peek("(") {
                        try parser.open()
                        try parser.point(into: &output)
                        try parser.close()
                    } else {
                        try parser.point(into: &output)
                    }
                }
            case "MULTILINESTRING":
                header(5, into: &output)
                try list(into: &output) { parser, output in
                    parser.header(2, into: &output)
                    try parser.lineString(into: &output)
                }
            case "MULTIPOLYGON":
                header(6, into: &output)
                try list(into: &output) { parser, output in
                    parser.header(3, into: &output)
                    try parser.polygon(into: &output)
                }
            case "GEOMETRYCOLLECTION", "GEOMCOLLECTION":
                header(7, into: &output)
                skipSpaces()
                if self.peekWord() == "EMPTY" {
                    _ = self.word()
                    append(0, into: &output)
                } else if peek("("), following(")") {
                    try open()
                    try close()
                    append(0, into: &output)
                } else {
                    try list(into: &output) { parser, output in try parser.geometry(into: &output, depth: depth + 1) }
                }
            case "":
                throw problem("it doesn’t start with a geometry’s name, like POINT or POLYGON")
            default:
                throw problem("\(word) isn’t one of \(serverName)’s geometries (POINT, LINESTRING, POLYGON, their MULTI forms, GEOMETRYCOLLECTION)")
            }
        }

        /// `(a, b, …)` where `item` reads each a, b…, with the count first.
        private mutating func list(into output: inout [UInt8], item: (inout WKTParser, inout [UInt8]) throws -> Void) throws {
            try refuseEmpty()
            try open()
            let countAt = output.count
            append(0, into: &output)
            var count: UInt32 = 0
            repeat {
                try item(&self, &output)
                count += 1
            } while accept(",")
            try close()
            write(count, at: countAt, in: &output)
        }

        /// `(x y, x y, …)` with at least two points.
        private mutating func lineString(into output: inout [UInt8]) throws {
            let points = try pointList(into: &output)
            guard points.count >= 2 else { throw problem("a LINESTRING needs at least two points") }
        }

        /// `((ring), (ring), …)`, each ring closed and at least four points long.
        private mutating func polygon(into output: inout [UInt8]) throws {
            try refuseEmpty()
            try open()
            let countAt = output.count
            append(0, into: &output)
            var count: UInt32 = 0
            repeat {
                let ring = try pointList(into: &output)
                guard ring.count >= 4 else { throw problem("a POLYGON’s ring needs at least four points") }
                guard ring.first == ring.last else { throw problem("a POLYGON’s ring must end where it starts") }
                count += 1
            } while accept(",")
            try close()
            write(count, at: countAt, in: &output)
        }

        /// `(x y, …)`: the count, then the points; returns them.
        private mutating func pointList(into output: inout [UInt8]) throws -> [[UInt64]] {
            try refuseEmpty()
            try open()
            let countAt = output.count
            append(0, into: &output)
            var points: [[UInt64]] = []
            repeat {
                points.append(try point(into: &output))
            } while accept(",")
            try close()
            write(UInt32(points.count), at: countAt, in: &output)
            return points
        }

        /// Two coordinates, checked and written in storage order; returns their bits.
        @discardableResult
        private mutating func point(into output: inout [UInt8]) throws -> [UInt64] {
            let first = try coordinate()
            let second = try coordinate()
            skipSpaces()
            if index < characters.count, characters[index] != UInt8(ascii: ","), characters[index] != UInt8(ascii: ")") {
                if (try? coordinate()) != nil { throw problem("\(serverName)’s points have two coordinates, and this one has more") }
                throw problem("a point needs two numbers")
            }
            if systems.isGeographic(srid) {
                let (latitude, longitude) = systems.isLatitudeFirst(srid) ? (first, second) : (second, first)
                guard (-90.0...90.0).contains(latitude) else {
                    throw MySQLValueError("Latitude \(MySQLNumberText.text(latitude)) is out of range for SRID \(srid): it must be from -90 to 90.")
                }
                guard longitude > -180, longitude <= 180 else {
                    throw MySQLValueError("Longitude \(MySQLNumberText.text(longitude)) is out of range for SRID \(srid): it must be over -180 and up to 180.")
                }
            }
            let (x, y) = systems.isLatitudeFirst(srid) ? (second, first) : (first, second)
            for value in [x, y] { output += (0..<8).map { UInt8(truncatingIfNeeded: value.bitPattern >> (8 * UInt64($0))) } }
            return [x.bitPattern, y.bitPattern]
        }

        /// A number.
        private mutating func coordinate() throws -> Double {
            skipSpaces()
            let start = index
            while index < characters.count, isNumberCharacter(characters[index]) { index += 1 }
            guard index > start, let value = Double(String(decoding: characters[start..<index], as: UTF8.self)), value.isFinite else {
                index = start
                throw problem("a point needs two numbers")
            }
            return value
        }

        /// Whether a byte can be part of a number: digits, a point, signs and exponents.
        private func isNumberCharacter(_ byte: UInt8) -> Bool {
            (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+")
                || byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E")
        }

        /// Refuses EMPTY, which MySQL only has for a collection.
        private mutating func refuseEmpty() throws {
            if peekWord() == "EMPTY" { throw problem("\(serverName) only has empty GEOMETRYCOLLECTIONs") }
        }

        /// The next word, upper-cased; "" when there isn’t one.
        private mutating func word() -> String {
            skipSpaces()
            let start = index
            while index < characters.count, (characters[index] | 0x20) >= UInt8(ascii: "a"), (characters[index] | 0x20) <= UInt8(ascii: "z") { index += 1 }
            return String(decoding: characters[start..<index], as: UTF8.self).uppercased()
        }

        /// The next word, upper-cased, without reading past it.
        private mutating func peekWord() -> String {
            let saved = index
            defer { index = saved }
            return word()
        }

        /// Reads past spaces, tabs and line breaks.
        private mutating func skipSpaces() {
            while index < characters.count, characters[index] == UInt8(ascii: " ") || characters[index] == UInt8(ascii: "\t")
                    || characters[index] == UInt8(ascii: "\n") || characters[index] == UInt8(ascii: "\r") { index += 1 }
        }

        /// Whether `character` comes next (spaces skipped).
        private mutating func peek(_ character: Unicode.Scalar) -> Bool {
            skipSpaces()
            return index < characters.count && characters[index] == UInt8(ascii: character)
        }

        /// Whether `character` comes right after the next one (spaces skipped).
        private mutating func following(_ character: Unicode.Scalar) -> Bool {
            let saved = index
            defer { index = saved }
            index += 1
            return peek(character)
        }

        /// Reads past `character` when it comes next; whether it did.
        private mutating func accept(_ character: Unicode.Scalar) -> Bool {
            guard peek(character) else { return false }
            index += 1
            return true
        }

        /// Reads past an opening parenthesis, or throws.
        private mutating func open() throws {
            guard accept("(") else { throw problem("an opening parenthesis is missing") }
        }

        /// Reads past a closing parenthesis, or throws.
        private mutating func close() throws {
            guard accept(")") else { throw problem("a closing parenthesis is missing") }
        }

        /// A geometry’s byte order and type.
        fileprivate func header(_ type: UInt32, into output: inout [UInt8]) {
            output.append(1)
            append(type, into: &output)
        }

        /// A count or type, little-endian.
        private func append(_ value: UInt32, into output: inout [UInt8]) {
            output += (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        }

        /// A count written over the placeholder at `position`, once the items are counted.
        private func write(_ value: UInt32, at position: Int, in output: inout [UInt8]) {
            for offset in 0..<4 { output[position + offset] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(offset))) }
        }

        /// The server’s name for sentences: MariaDB for its systems, MySQL otherwise.
        private var serverName: String { mySQLOrMariaDB(isMariaDB: systems.isMariaDB) }

        /// The sentence for WKT that doesn’t read, saying where.
        private func problem(_ reason: String) -> MySQLValueError {
            MySQLValueError("That isn’t WKT \(serverName) reads: \(reason) (at character \(index + 1)). Write it like POINT(1 2) or POLYGON((0 0,1 0,1 1,0 0)).")
        }
    }
}

/// One server’s spatial reference systems: MySQL’s own, and the geographic ones the server defines besides, as its
/// session read them when it started. A value is read and written by the systems of the server it comes from or goes
/// to, since two servers may define one SRID differently (latitude first on one, longitude first or projected on the
/// other).
public struct MySQLSpatialSystems: Hashable, Sendable, Codable {
    /// The geographic systems the server defines beyond MySQL’s own list, by SRID: whether each is latitude first.
    var defined: [UInt32: Bool]
    /// The server keeps every point as written, x first, and checks no SRID’s points as latitude and longitude: MariaDB.
    /// Nil for MySQL.
    var isPlanar: Bool?

    /// MySQL’s own systems, and the server’s `defined` besides.
    init(defined: [UInt32: Bool] = [:]) {
        self.defined = defined
    }

    /// MariaDB’s: no system is latitude first or geographic.
    public static let mariaDB: MySQLSpatialSystems = {
        var systems = MySQLSpatialSystems()
        systems.isPlanar = true
        return systems
    }()

    /// These are a MariaDB server’s systems.
    var isMariaDB: Bool { isPlanar == true }

    /// MySQL’s own systems alone, as a server has them until its own are read.
    public static let builtIn = MySQLSpatialSystems()

    /// Whether an SRID’s WKT is written latitude first, the other way round from how MySQL stores it.
    public func isLatitudeFirst(_ srid: UInt32) -> Bool {
        if isPlanar == true { return false }
        if MySQLSpatial.isListedLatitudeFirst(srid) { return true }
        guard srid != 0, !MySQLSpatial.longitudeFirst.contains(srid) else { return false }
        return defined[srid] ?? false
    }

    /// Whether an SRID is a geographic system (latitude and longitude in degrees), MySQL’s own or the server’s.
    public func isGeographic(_ srid: UInt32) -> Bool {
        if isPlanar == true { return false }
        return MySQLSpatial.isListedGeographic(srid) || (srid != 0 && defined[srid] != nil)
    }
}

// MARK: Vectors

/// VECTOR values (MySQL 9 and later): 4-byte little-endian floats, written as a JSON array (`[1,2.5]`).
enum MySQLVector {
    /// A vector as a JSON array, cut at `limit` characters; bytes that aren’t whole floats read as hex.
    static func text(_ bytes: UnsafeRawBufferPointer, limit: Int?) -> (text: String, isTruncated: Bool) {
        guard bytes.count % 4 == 0 else { return MySQLHex.text(bytes, limit: limit) }
        var parts: [String] = []
        parts.reserveCapacity(bytes.count / 4)
        var index = 0
        while index < bytes.count {
            let raw = UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
            parts.append(MySQLNumberText.text(Float(bitPattern: raw)))
            index += 4
        }
        return MySQLText.cut("[" + parts.joined(separator: ",") + "]", at: limit)
    }

    /// A vector’s bytes from a JSON array of numbers; throws a sentence for other text.
    static func bytes(of text: String) throws -> [UInt8] {
        guard case .array(let items)? = try? RelationalJSONParser.parse(text) else {
            throw MySQLValueError("A vector is written as a JSON array of numbers, like [1,2.5].")
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(items.count * 4)
        for item in items {
            guard case .number(let number) = item, let value = Float(number), value.isFinite else {
                throw MySQLValueError("A vector holds only numbers that fit a FLOAT, like [1,2.5].")
            }
            bytes += (0..<4).map { UInt8(truncatingIfNeeded: value.bitPattern >> (8 * UInt32($0))) }
        }
        return bytes
    }
}
