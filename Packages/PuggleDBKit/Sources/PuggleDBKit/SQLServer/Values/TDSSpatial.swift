import Foundation

/// `geometry` and `geography` values as well-known text (WKT), the way SQL Server writes them (`POINT (1 2)`,
/// `POLYGON ((0 0, 3 0, 3 3, 0 0))`, `CURVEPOLYGON (CIRCULARSTRING (…))`), led by `SRID=n;` when the SRID isn’t the
/// type’s default (4326 for geography, 0 for geometry), so no value loses its reference system.
///
/// The binary form (version 1, and version 2 with curves) holds points, then figures that cut the points into parts,
/// then shapes in pre-order that say what each part is. Geography stores latitude first; WKT writes longitude first.
/// PuggleDB never writes this form itself: the server marks each value valid or not and trusts that mark, so edits go
/// to the server as WKT for it to read.
enum TDSSpatial {
    /// The SRID a type’s WKT means when it doesn’t say.
    static func defaultSRID(isGeography: Bool) -> Int { isGeography ? 4326 : 0 }

    /// A value’s WKT; nil for the null instance (SRID −1). Throws when the bytes aren’t a version 1 or 2 value.
    static func text(_ bytes: UnsafeRawBufferPointer, isGeography: Bool) throws -> String? {
        var reader = Reader(bytes: bytes)
        let srid = Int(Int32(bitPattern: try reader.uint32()))
        if srid == -1 { return nil }
        let version = try reader.byte()
        guard version == 1 || version == 2 else { throw Malformed() }
        let properties = try reader.byte()
        let hasZ = properties & 0x01 != 0
        let hasM = properties & 0x02 != 0
        let isSinglePoint = properties & 0x08 != 0
        let isSingleSegment = properties & 0x10 != 0

        var data = Value(isGeography: isGeography, version: version)
        let pointCount: Int
        if isSinglePoint {
            pointCount = 1
        } else if isSingleSegment {
            pointCount = 2
        } else {
            pointCount = Int(try reader.uint32())
        }
        guard pointCount <= bytes.count / 16 else { throw Malformed() }
        data.points.reserveCapacity(pointCount)
        for _ in 0..<pointCount { data.points.append((try reader.double(), try reader.double())) }
        if hasZ { data.z = try (0..<pointCount).map { _ in try reader.double() } }
        if hasM { data.m = try (0..<pointCount).map { _ in try reader.double() } }
        if isSinglePoint || isSingleSegment {
            data.figures = [(1, 0)]
            data.shapes = [(-1, 0, isSinglePoint ? 1 : 2)]
        } else {
            let figureCount = Int(try reader.uint32())
            guard figureCount <= bytes.count / 5 else { throw Malformed() }
            for _ in 0..<figureCount { data.figures.append((try reader.byte(), Int(Int32(bitPattern: try reader.uint32())))) }
            let shapeCount = Int(try reader.uint32())
            guard shapeCount > 0, shapeCount <= bytes.count / 9 else { throw Malformed() }
            for _ in 0..<shapeCount {
                data.shapes.append((Int(Int32(bitPattern: try reader.uint32())), Int(Int32(bitPattern: try reader.uint32())), try reader.byte()))
            }
            if version == 2, !reader.atEnd {
                let segmentCount = Int(try reader.uint32())
                guard segmentCount <= bytes.count else { throw Malformed() }
                data.segments = try (0..<segmentCount).map { _ in try reader.byte() }
            }
        }
        guard data.isConsistent else { throw Malformed() }
        var writer = Writer(data: data)
        let wkt = try writer.shape(0, tagged: true)
        return srid == defaultSRID(isGeography: isGeography) ? wkt : "SRID=\(srid);" + wkt
    }

    /// Bytes that aren’t a spatial value.
    struct Malformed: Error {}

    /// The SRID and WKT of a canonical text: `SRID=3857;POINT (1 2)` is (3857, `POINT (1 2)`); text without the prefix
    /// has the type’s default SRID.
    static func parts(of text: String, isGeography: Bool) -> (srid: Int, wkt: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.uppercased().hasPrefix("SRID="), let semicolon = trimmed.firstIndex(of: ";"),
              let srid = Int(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5)..<semicolon].trimmingCharacters(in: .whitespaces)) else {
            return (defaultSRID(isGeography: isGeography), trimmed)
        }
        return (srid, String(trimmed[trimmed.index(after: semicolon)...]).trimmingCharacters(in: .whitespaces))
    }

    // MARK: The parts of a value

    /// A value’s points, figures, shapes and segments, as the binary form holds them.
    private struct Value {
        let isGeography: Bool
        let version: UInt8
        /// As stored: (x, y) for geometry, (latitude, longitude) for geography.
        var points: [(Double, Double)] = []
        var z: [Double]?
        var m: [Double]?
        /// Each figure’s attribute and first point.
        var figures: [(attribute: UInt8, point: Int)] = []
        /// Each shape’s parent (−1 for none), first figure (−1 when empty) and OpenGIS type.
        var shapes: [(parent: Int, figure: Int, type: UInt8)] = []
        var segments: [UInt8] = []

        /// Every offset points inside the value, and parents come before their children.
        var isConsistent: Bool {
            figures.allSatisfy { $0.point >= 0 && $0.point <= points.count }
                && shapes.enumerated().allSatisfy { index, shape in shape.parent < index && shape.figure >= -1 && shape.figure < Swift.max(figures.count, 1) }
                && shapes.first?.parent == -1
        }

        /// The points of figure `index`.
        func pointRange(ofFigure index: Int) -> Swift.Range<Int> {
            let start = figures[index].point
            let end = index + 1 < figures.count ? figures[index + 1].point : points.count
            return start..<Swift.max(start, end)
        }

        /// The figures of leaf shape `index`: from its first figure to the next shape’s that has one.
        func figureRange(ofShape index: Int) -> Swift.Range<Int> {
            let start = shapes[index].figure
            guard start >= 0 else { return 0..<0 }
            let end = shapes[(index + 1)...].first(where: { $0.figure >= 0 })?.figure ?? figures.count
            return start..<Swift.max(start, end)
        }
    }

    // MARK: Writing WKT

    /// Writes a value’s shapes as WKT.
    private struct Writer {
        let data: Value
        /// The next segment of a compound curve; figures are visited in order, so their segments come in order.
        var segment = 0

        static let names: [UInt8: String] = [
            1: "POINT", 2: "LINESTRING", 3: "POLYGON", 4: "MULTIPOINT", 5: "MULTILINESTRING", 6: "MULTIPOLYGON", 7: "GEOMETRYCOLLECTION",
            8: "CIRCULARSTRING", 9: "COMPOUNDCURVE", 10: "CURVEPOLYGON", 11: "FULLGLOBE",
        ]

        /// Shape `index` as WKT, with its type’s name first when `tagged` (inside a MULTI… shape the parts have none).
        mutating func shape(_ index: Int, tagged: Bool) throws -> String {
            let shape = data.shapes[index]
            guard let name = Self.names[shape.type] else { throw Malformed() }
            if shape.type == 11 { return "FULLGLOBE" }
            let body: String?
            switch shape.type {
            case 4, 5, 6, 7:
                let children = data.shapes.indices.filter { data.shapes[$0].parent == index }
                var parts: [String] = []
                for child in children { parts.append(try self.shape(child, tagged: shape.type == 7)) }
                body = parts.isEmpty ? nil : "(" + parts.joined(separator: ", ") + ")"
            default:
                let figures = data.figureRange(ofShape: index)
                if figures.isEmpty {
                    body = nil
                } else {
                    switch shape.type {
                    case 1: body = "(" + point(data.pointRange(ofFigure: figures.lowerBound).lowerBound) + ")"
                    case 2, 8: body = coordinates(ofFigure: figures.lowerBound)
                    case 3: body = "(" + figures.map(coordinates(ofFigure:)).joined(separator: ", ") + ")"
                    case 9: body = "(" + (try curveParts(ofFigure: figures.lowerBound)).joined(separator: ", ") + ")"
                    default:
                        var rings: [String] = []
                        for figure in figures { rings.append(try ring(figure)) }
                        body = "(" + rings.joined(separator: ", ") + ")"
                    }
                }
            }
            guard let body else { return tagged ? name + " EMPTY" : "EMPTY" }
            return tagged ? name + " " + body : body
        }

        /// A curve polygon’s ring: a line string’s points, or a circular string or compound curve with its name.
        private mutating func ring(_ figure: Int) throws -> String {
            switch data.figures[figure].attribute {
            case 2: return "CIRCULARSTRING " + coordinates(ofFigure: figure)
            case 3: return "COMPOUNDCURVE (" + (try curveParts(ofFigure: figure)).joined(separator: ", ") + ")"
            default: return coordinates(ofFigure: figure)
            }
        }

        /// A compound curve’s parts: runs of line segments as `(…)` and runs of arcs as `CIRCULARSTRING (…)`, each run
        /// sharing its first point with the last run’s end.
        private mutating func curveParts(ofFigure figure: Int) throws -> [String] {
            let points = data.pointRange(ofFigure: figure)
            switch data.figures[figure].attribute {
            case 1: return [coordinates(ofFigure: figure)]
            case 2: return ["CIRCULARSTRING " + coordinates(ofFigure: figure)]
            default: break
            }
            var parts: [String] = []
            var cursor = points.lowerBound
            while cursor < points.upperBound - 1 {
                guard segment < data.segments.count else { throw Malformed() }
                let first = data.segments[segment]
                guard first == 2 || first == 3 else { throw Malformed() }
                let isArc = first == 3
                var count = 1
                segment += 1
                while segment < data.segments.count, data.segments[segment] == (isArc ? 1 : 0) {
                    count += 1
                    segment += 1
                }
                let end = cursor + count * (isArc ? 2 : 1)
                guard end < points.upperBound else { throw Malformed() }
                let text = "(" + (cursor...end).map(point).joined(separator: ", ") + ")"
                parts.append(isArc ? "CIRCULARSTRING " + text : text)
                cursor = end
            }
            return parts
        }

        /// `(x y, x y, …)` for a figure’s points.
        private func coordinates(ofFigure figure: Int) -> String {
            "(" + data.pointRange(ofFigure: figure).map(point).joined(separator: ", ") + ")"
        }

        /// `x y`, then Z and M as SQL Server writes them: a missing Z is `NULL` only when an M follows, and a missing
        /// M is left out.
        private func point(_ index: Int) -> String {
            let stored = data.points[index]
            let (x, y) = data.isGeography ? (stored.1, stored.0) : (stored.0, stored.1)
            var text = number(x) + " " + number(y)
            let z = data.z.map { $0[index] }.flatMap { $0.isNaN ? nil : $0 }
            let m = data.m.map { $0[index] }.flatMap { $0.isNaN ? nil : $0 }
            if let m {
                text += " " + (z.map(number) ?? "NULL") + " " + number(m)
            } else if let z {
                text += " " + number(z)
            }
            return text
        }

        private func number(_ value: Double) -> String {
            value == 0 ? "0" : TDSNumbers.shortest(value)
        }
    }

    // MARK: Reading the binary form

    /// Reads the binary form’s little-endian fields in order.
    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var offset = 0

        var atEnd: Bool { offset >= bytes.count }

        mutating func byte() throws -> UInt8 {
            guard offset < bytes.count else { throw Malformed() }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func uint32() throws -> UInt32 {
            guard offset + 4 <= bytes.count else { throw Malformed() }
            defer { offset += 4 }
            return UInt32(TDSBytes.unsigned(bytes, offset, 4))
        }

        mutating func double() throws -> Double {
            guard offset + 8 <= bytes.count else { throw Malformed() }
            defer { offset += 8 }
            return Double(bitPattern: TDSBytes.unsigned(bytes, offset, 8))
        }
    }

    // MARK: Checking WKT

    /// Why text can’t be a `geometry` or `geography` value, checked before an edit is sent; nil when it reads as one.
    /// It checks the WKT’s shape (names, parentheses, numbers, enough points, closed rings, latitudes within ±90 for
    /// geography); the server checks the rest.
    static func problem(with text: String, isGeography: Bool) -> String? {
        let (srid, wkt) = parts(of: text, isGeography: isGeography)
        if isGeography, !(4120...4999).contains(srid) {
            return "SRID \(srid) isn’t one geography takes: its SRIDs run from 4120 to 4999 (4326 is the usual one)."
        }
        var checker = Checker(text: wkt, isGeography: isGeography)
        do {
            try checker.shape()
            checker.skipSpaces()
            guard checker.atEnd else { throw Checker.Problem("there’s more after the end of the shape") }
            return nil
        } catch let problem as Checker.Problem {
            return "That isn’t well-known text (WKT): \(problem.reason). Write shapes like POINT (1 2) or POLYGON ((0 0, 4 0, 4 4, 0 0))."
        } catch {
            return nil
        }
    }

    /// Reads WKT shape by shape to say what’s wrong with it.
    private struct Checker {
        struct Problem: Error {
            let reason: String
            init(_ reason: String) { self.reason = reason }
        }

        let bytes: [UInt8]
        let isGeography: Bool
        var index = 0

        init(text: String, isGeography: Bool) {
            bytes = Array(text.utf8)
            self.isGeography = isGeography
        }

        var atEnd: Bool { index >= bytes.count }

        mutating func skipSpaces() {
            while index < bytes.count, bytes[index] == 0x20 || (0x09...0x0D).contains(bytes[index]) { index += 1 }
        }

        mutating func word() -> String {
            skipSpaces()
            let start = index
            while index < bytes.count, (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(bytes[index] & 0xDF) { index += 1 }
            return String(decoding: bytes[start..<index], as: UTF8.self).uppercased()
        }

        mutating func take(_ byte: UInt8) -> Bool {
            skipSpaces()
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        mutating func expect(_ byte: UInt8, _ what: String) throws {
            guard take(byte) else { throw Problem("\(what) is missing") }
        }

        /// Whether `EMPTY` comes next (taking it).
        mutating func empty() -> Bool {
            let start = index
            if word() == "EMPTY" { return true }
            index = start
            return false
        }

        /// One shape, named.
        mutating func shape() throws {
            let name = word()
            switch name {
            case "POINT": try body { try $0.pointBody() }
            case "LINESTRING": try body { _ = try $0.coordinates(minimum: 2, of: "a LINESTRING") }
            case "CIRCULARSTRING": try body { try $0.circular() }
            case "POLYGON": try body { try $0.rings(curved: false) }
            case "CURVEPOLYGON": try body { try $0.rings(curved: true) }
            case "COMPOUNDCURVE": try body { try $0.compound() }
            case "MULTIPOINT": try body { try $0.list { try $0.multiPoint() } }
            case "MULTILINESTRING": try body { try $0.list { if !$0.empty() { _ = try $0.coordinates(minimum: 2, of: "a LINESTRING") } } }
            case "MULTIPOLYGON": try body { try $0.list { if !$0.empty() { try $0.rings(curved: false) } } }
            case "GEOMETRYCOLLECTION": try body { try $0.list { try $0.shape() } }
            case "FULLGLOBE":
                guard isGeography else { throw Problem("FULLGLOBE is only for geography") }
            case "": throw Problem("it should start with a shape’s name, like POINT or POLYGON")
            default: throw Problem("“\(name)” isn’t a shape SQL Server knows")
            }
        }

        /// `EMPTY`, or what `inside` reads.
        mutating func body(_ inside: (inout Checker) throws -> Void) throws {
            if empty() { return }
            try inside(&self)
        }

        /// `( item, item, … )`.
        mutating func list(_ item: (inout Checker) throws -> Void) throws {
            try expect(UInt8(ascii: "("), "an opening parenthesis")
            repeat { try item(&self) } while take(UInt8(ascii: ","))
            try expect(UInt8(ascii: ")"), "a closing parenthesis")
        }

        mutating func pointBody() throws {
            try expect(UInt8(ascii: "("), "an opening parenthesis")
            _ = try coordinate()
            try expect(UInt8(ascii: ")"), "a closing parenthesis")
        }

        /// A MULTIPOINT’s point: `(x y)`, `x y` or `EMPTY`.
        mutating func multiPoint() throws {
            if empty() { return }
            if take(UInt8(ascii: "(")) {
                _ = try coordinate()
                try expect(UInt8(ascii: ")"), "a closing parenthesis")
            } else {
                _ = try coordinate()
            }
        }

        /// `(x y, …)` with at least `minimum` points.
        mutating func coordinates(minimum: Int, of what: String) throws -> [(Double, Double)] {
            try expect(UInt8(ascii: "("), "an opening parenthesis")
            var points: [(Double, Double)] = []
            repeat { points.append(try coordinate()) } while take(UInt8(ascii: ","))
            try expect(UInt8(ascii: ")"), "a closing parenthesis")
            guard points.count >= minimum else { throw Problem("\(what) needs at least \(minimum) points") }
            return points
        }

        mutating func circular() throws {
            let points = try coordinates(minimum: 3, of: "a CIRCULARSTRING")
            guard points.count % 2 == 1 else { throw Problem("a CIRCULARSTRING needs an odd number of points") }
        }

        /// A polygon’s rings, each closed with at least four points; a curve polygon’s may be circular strings or
        /// compound curves.
        mutating func rings(curved: Bool) throws {
            try list { checker in
                if curved {
                    let start = checker.index
                    switch checker.word() {
                    case "CIRCULARSTRING": try checker.circular()
                        return
                    case "COMPOUNDCURVE": try checker.compound()
                        return
                    default: checker.index = start
                    }
                }
                let points = try checker.coordinates(minimum: 4, of: "a polygon’s ring")
                guard let first = points.first, let last = points.last, first == last else { throw Problem("a polygon’s ring must end where it starts") }
            }
        }

        /// A compound curve’s parts: `(x y, …)` line strings and `CIRCULARSTRING (…)`.
        mutating func compound() throws {
            try list { checker in
                let start = checker.index
                if checker.word() == "CIRCULARSTRING" {
                    try checker.circular()
                } else {
                    checker.index = start
                    _ = try checker.coordinates(minimum: 2, of: "a compound curve’s line")
                }
            }
        }

        /// `x y [z [m]]`, where Z and M may be NULL.
        mutating func coordinate() throws -> (Double, Double) {
            let x = try number(allowsNull: false)
            let y = try number(allowsNull: false)
            if isGeography, !(-90...90).contains(y) { throw Problem("a latitude (the second number) must be between -90 and 90") }
            for _ in 0..<2 {
                skipSpaces()
                guard index < bytes.count, bytes[index] != UInt8(ascii: ","), bytes[index] != UInt8(ascii: ")") else { break }
                _ = try number(allowsNull: true)
            }
            return (x, y)
        }

        mutating func number(allowsNull: Bool) throws -> Double {
            skipSpaces()
            let start = index
            while index < bytes.count, bytes[index] != 0x20, bytes[index] != UInt8(ascii: ","), bytes[index] != UInt8(ascii: ")"),
                  bytes[index] != UInt8(ascii: "("), !(0x09...0x0D).contains(bytes[index]) { index += 1 }
            let text = String(decoding: bytes[start..<index], as: UTF8.self)
            if allowsNull, text.uppercased() == "NULL" { return .nan }
            guard let value = Double(text), value.isFinite, !text.contains(where: { $0 == "x" || $0 == "X" }) else {
                throw Problem(text.isEmpty ? "a number is missing" : "“\(text)” isn’t a number")
            }
            return value
        }
    }
}
