import Foundation

/// GEOMETRY and GEOGRAPHY values as text. Amazon Redshift sends a shape as the hex of its extended well-known binary
/// (EWKB); a cell shows it, and an editor starts from it, as extended well-known text (EWKT), as `ST_AsEWKT` writes it:
/// "POINT(1 2)", "SRID=4326;LINESTRING(0 0,1 1)", "POINT Z (1 2 3)". What a person types back is sent with
/// `ST_GeomFromEWKT` or `ST_GeogFromText` (`RedshiftLiterals.typed`).
///
/// [Querying spatial data](https://docs.aws.amazon.com/redshift/latest/dg/geospatial-overview.html) describes the
/// formats.
enum RedshiftSpatialText {
    /// The EWKT of a shape's hex EWKB, with its SRID when it has one; nil for text that isn't hex EWKB.
    static func text(ofHex hex: String) -> String? {
        guard let bytes = RedshiftValueSemantics.hexBytes(hex), !bytes.isEmpty else { return nil }
        var reader = Reader(bytes: Array(bytes))
        guard let shape = reader.shape(depth: 0), reader.isAtEnd else { return nil }
        guard let srid = shape.srid, srid != 0 else { return shape.text }
        return "SRID=\(srid);" + shape.text
    }

    /// The shapes' names, as WKT starts with them.
    static let names = ["POINT", "LINESTRING", "POLYGON", "MULTIPOINT", "MULTILINESTRING", "MULTIPOLYGON", "GEOMETRYCOLLECTION"]

    /// Whether text reads as EWKT: an optional "SRID=4326;", then a shape's name.
    static func looksLikeText(_ text: String) -> Bool {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()[...]
        if rest.hasPrefix("SRID=") {
            guard let semicolon = rest.firstIndex(of: ";"), Int(rest[rest.index(rest.startIndex, offsetBy: 5)..<semicolon]) != nil else { return false }
            rest = rest[rest.index(after: semicolon)...].drop(while: { $0 == " " })
        }
        let word = rest.prefix { $0.isLetter }
        return names.contains(String(word))
    }

    /// One shape as WKT: its name, its dimensions' letters and its body ("POINT Z (1 2 3)"), and the SRID its header
    /// gave.
    private struct Shape {
        var name: String
        /// " Z ", " M ", " ZM ", or nothing for two dimensions.
        var dimensions: String
        /// "(1 2)", "((0 0,1 0,1 1,0 0))", "EMPTY".
        var body: String
        var srid: UInt32?

        var text: String {
            body == "EMPTY" ? name + (dimensions.isEmpty ? " " : dimensions) + body : name + dimensions + body
        }
    }

    /// Reads EWKB (and ISO WKB's Z, M and ZM type codes) a byte at a time; every count is checked against the bytes
    /// left, so a value that lies about its size reads as nothing rather than running past its end.
    private struct Reader {
        let bytes: [UInt8]
        var offset = 0

        var isAtEnd: Bool { offset == bytes.count }

        mutating func shape(depth: Int) -> Shape? {
            guard depth < 32, offset < bytes.count, bytes[offset] <= 1 else { return nil }
            let littleEndian = bytes[offset] == 1
            offset += 1
            guard let raw = number(littleEndian) else { return nil }
            var srid: UInt32?
            if raw & 0x2000_0000 != 0 {
                guard let value = number(littleEndian) else { return nil }
                srid = value
            }
            var hasZ = raw & 0x8000_0000 != 0
            var hasM = raw & 0x4000_0000 != 0
            var code = raw & 0x0FFF_FFFF
            switch code / 1000 {
            case 0: break
            case 1: hasZ = true
            case 2: hasM = true
            case 3: (hasZ, hasM) = (true, true)
            default: return nil
            }
            code %= 1000
            guard (1...7).contains(code) else { return nil }
            let count = 2 + (hasZ ? 1 : 0) + (hasM ? 1 : 0)
            let dimensions = hasZ && hasM ? " ZM " : hasZ ? " Z " : hasM ? " M " : ""
            guard let body = body(code: code, coordinates: count, littleEndian: littleEndian, depth: depth) else { return nil }
            return Shape(name: RedshiftSpatialText.names[Int(code) - 1], dimensions: dimensions, body: body, srid: srid)
        }

        private mutating func body(code: UInt32, coordinates: Int, littleEndian: Bool, depth: Int) -> String? {
            switch code {
            case 1:
                guard let point = point(coordinates, littleEndian) else { return nil }
                return point.allSatisfy(\.isNaN) ? "EMPTY" : "(" + Self.written(point) + ")"
            case 2:
                return points(coordinates, littleEndian).map { $0.isEmpty ? "EMPTY" : "(" + $0 + ")" }
            case 3:
                return rings(coordinates, littleEndian)
            default:
                guard let count = number(littleEndian), Int(count) <= (bytes.count - offset) / 5 else { return nil }
                guard count > 0 else { return "EMPTY" }
                var members: [String] = []
                for _ in 0..<count {
                    guard let member = shape(depth: depth + 1) else { return nil }
                    // A multi-shape's members are written without their names; a collection's with them.
                    members.append(code == 7 ? member.text : member.body)
                }
                return "(" + members.joined(separator: ",") + ")"
            }
        }

        private mutating func rings(_ coordinates: Int, _ littleEndian: Bool) -> String? {
            guard let count = number(littleEndian), Int(count) <= (bytes.count - offset) / 4 else { return nil }
            guard count > 0 else { return "EMPTY" }
            var rings: [String] = []
            for _ in 0..<count {
                guard let ring = points(coordinates, littleEndian) else { return nil }
                rings.append("(" + ring + ")")
            }
            return "(" + rings.joined(separator: ",") + ")"
        }

        /// A count, then that many points: "0 0,1 1".
        private mutating func points(_ coordinates: Int, _ littleEndian: Bool) -> String? {
            guard let count = number(littleEndian), Int(count) <= (bytes.count - offset) / (8 * coordinates) else { return nil }
            var points: [String] = []
            for _ in 0..<count {
                guard let point = point(coordinates, littleEndian) else { return nil }
                points.append(Self.written(point))
            }
            return points.joined(separator: ",")
        }

        private mutating func point(_ coordinates: Int, _ littleEndian: Bool) -> [Double]? {
            var values: [Double] = []
            for _ in 0..<coordinates {
                guard offset + 8 <= bytes.count else { return nil }
                var bits: UInt64 = 0
                for index in 0..<8 {
                    let byte = UInt64(bytes[offset + (littleEndian ? 7 - index : index)])
                    bits = bits << 8 | byte
                }
                offset += 8
                values.append(Double(bitPattern: bits))
            }
            return values
        }

        private mutating func number(_ littleEndian: Bool) -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            var value: UInt32 = 0
            for index in 0..<4 {
                value = value << 8 | UInt32(bytes[offset + (littleEndian ? 3 - index : index)])
            }
            offset += 4
            return value
        }

        /// A point's coordinates as WKT writes them, with up to 15 significant digits: "1 2", "0.5 -71.0598".
        static func written(_ point: [Double]) -> String {
            point.map { value in
                let text = String(format: "%.15g", value)
                return text == "-0" ? "0" : text
            }.joined(separator: " ")
        }
    }
}
