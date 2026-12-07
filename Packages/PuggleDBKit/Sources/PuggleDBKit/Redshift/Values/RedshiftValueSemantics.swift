import Foundation

extension RedshiftDialect {
    /// How Redshift's values show, compare, check and edit (rs-core).
    public var values: any RelationalValueSemantics { RedshiftValueSemantics() }
}

/// How Amazon Redshift's values show, compare, check and edit, from the text the server sends for them.
///
/// Redshift's own types:
/// - SUPER shows as JSON on one line, edits laid out, and is checked as JSON (`JSON_PARSE` reads it back);
/// - GEOMETRY and GEOGRAPHY, sent as hex EWKB, show and edit as EWKT ("SRID=4326;POINT(1 2)");
/// - VARBYTE shows as the server's hex and is checked as hex, its length in bytes;
/// - HLLSKETCH shows as the server sends it (JSON for a sparse sketch, Base64 for a dense one);
/// - TIMETZ sorts by the instant it names, then by its offset; both kinds of INTERVAL sort by length.
///
/// The common types read as PostgreSQL's code reads them, with Redshift's rules where they differ: CHAR and VARCHAR
/// lengths count bytes, not characters (VARCHAR and TEXT without a length hold 256, CHAR 1), and CHAR holds only
/// single-byte characters; integers and DECIMAL take no `0x` or `1_000`; and floating point values, which arrive with
/// every digit (`extra_float_digits`), show and edit with the fewest digits that read back as the same number.
///
/// An import checks each value with `problem(with:for:)` before its row is sent, so the sentences say what the column
/// takes, as the import's own checks (`RedshiftImportChecks`) do.
///
/// [Data types](https://docs.aws.amazon.com/redshift/latest/dg/c_Supported_data_types.html) describes each type.
public struct RedshiftValueSemantics: RelationalValueSemantics {
    public init() {}

    /// The bytes VARCHAR and TEXT hold without a length, as Redshift makes them.
    static let defaultVarcharLength = 256
    /// The bytes VARBYTE holds without a length.
    static let defaultVarbyteLength = 64_000

    /// Which of Redshift's types a column holds, by its name as SQL writes it ("character varying(256)", "super"), with
    /// the lengths and precision the name gives (MAX as the most the type holds).
    enum Kind: Equatable {
        case superValue
        case varbyte(length: Int?)
        case geometry
        case geography
        case hllSketch
        case character(length: Int?)
        case varchar(length: Int?)
        case integer(name: String)
        case decimal(precision: Int?, scale: Int?)
        case real
        case doublePrecision
        case timeWithTimeZone
        case other
    }

    static func kind(of type: RelationalColumnType) -> Kind {
        let numbers = modifiers(of: type.name)
        switch RedshiftLiterals.baseTypeName(type.name) {
        case "super": return .superValue
        case "varbyte", "varbinary", "binary varying": return .varbyte(length: length(in: type.name, max: 16 << 20))
        case "geometry": return .geometry
        case "geography": return .geography
        case "hllsketch": return .hllSketch
        case "character", "char", "nchar", "bpchar": return .character(length: length(in: type.name, max: 4096))
        case "character varying", "varchar", "nvarchar", "text": return .varchar(length: length(in: type.name, max: 65535))
        case "smallint", "int2": return .integer(name: "smallint")
        case "integer", "int", "int4": return .integer(name: "integer")
        case "bigint", "int8": return .integer(name: "bigint")
        case "numeric", "decimal": return .decimal(precision: numbers.first, scale: numbers.count > 1 ? numbers[1] : nil)
        case "real", "float4": return .real
        case "double precision", "float8", "float": return .doublePrecision
        case "time with time zone", "timetz": return .timeWithTimeZone
        default:
            switch type.category {
            case .json: return .superValue
            case .binary: return .varbyte(length: nil)
            case .spatial: return .geometry
            default: return .other
            }
        }
    }

    /// The numbers in a type name's parentheses: "numeric(18,2)" is [18, 2], "varbyte(10)" is [10].
    static func modifiers(of name: String) -> [Int] {
        guard let open = name.firstIndex(of: "("), let close = name[open...].firstIndex(of: ")") else { return [] }
        return name[name.index(after: open)..<close].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// The length a type's name gives, "varchar(40)"'s 40, with MAX as `max`; nil when it names none.
    static func length(in name: String, max: Int) -> Int? {
        guard let open = name.firstIndex(of: "("), let close = name[open...].firstIndex(of: ")") else { return nil }
        let inside = name[name.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        return inside.lowercased() == "max" ? max : Int(inside)
    }

    // MARK: Showing

    /// SUPER on one line; GEOMETRY and GEOGRAPHY as EWKT; VARBYTE's hex as the server sends it; floating point with the
    /// fewest digits that read back as the same number; everything else as PostgreSQL's code shows it (booleans as
    /// true and false). Long values are cut at `limit` characters with "…", line breaks shown as "⏎".
    public func display(_ text: String, type: RelationalColumnType, limit: Int) -> String {
        switch Self.kind(of: type) {
        case .superValue:
            return PGValueDisplay.cut(PGJSONText.oneLine(text), limit: limit, replacingNewlines: true)
        case .geometry, .geography:
            return PGValueDisplay.cut(RedshiftSpatialText.text(ofHex: text) ?? text, limit: limit, replacingNewlines: true)
        case .varbyte:
            return PGValueDisplay.cut(text, limit: limit, replacingNewlines: false)
        case .hllSketch:
            return PGValueDisplay.cut(text.hasPrefix("{") ? PGJSONText.oneLine(text) : text, limit: limit, replacingNewlines: true)
        case .real:
            return Self.shortest(text, isReal: true)
        case .doublePrecision:
            return Self.shortest(text, isReal: false)
        default:
            return PostgresDialect.valueSemantics.display(text, type: type, limit: limit)
        }
    }

    /// A floating point value's text with the fewest digits that read back as the same number: Redshift sends
    /// "0.10000000000000001" for 0.1 so nothing is lost, and this shows "0.1". NaN, the infinities and text that isn't
    /// a number stay as they are.
    static func shortest(_ text: String, isReal: Bool) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        var shown: String
        if isReal {
            guard let value = Float(trimmed), value.isFinite else { return text }
            shown = "\(value)"
        } else {
            guard let value = Double(trimmed), value.isFinite else { return text }
            shown = "\(value)"
        }
        if shown.hasSuffix(".0") { shown.removeLast(2) }
        return shown
    }

    // MARK: Comparing

    /// VARBYTE by its bytes; TIMETZ by the instant it names, then by its offset; SUPER's numbers by value and its other
    /// values by their text; GEOMETRY, GEOGRAPHY and HLLSKETCH by their text; everything else in PostgreSQL's order
    /// for the type. NULLs go last.
    public func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        guard let left = lhs, let right = rhs else {
            return PostgresDialect.valueSemantics.compare(lhs, rhs, type: type)
        }
        switch Self.kind(of: type) {
        case .varbyte:
            // Hex digits sort as the bytes they write when both are written in one case.
            return PGValueOrder.codePoints(left.lowercased(), right.lowercased())
        case .geometry, .geography, .hllSketch:
            return PGValueOrder.codePoints(left, right)
        case .superValue:
            if let leftNumber = RelationalDecimalText(left), leftNumber.kind == .finite, let rightNumber = RelationalDecimalText(right),
               rightNumber.kind == .finite {
                return RelationalDecimalText.compare(leftNumber, rightNumber)
            }
            return PGValueOrder.codePoints(left, right)
        case .timeWithTimeZone:
            switch (Self.timeWithTimeZone(left), Self.timeWithTimeZone(right)) {
            case (let l?, let r?):
                if l.utc != r.utc { return l.utc < r.utc ? .orderedAscending : .orderedDescending }
                // The same instant: the offset further east first, as Redshift orders them.
                if l.offset != r.offset { return l.offset > r.offset ? .orderedAscending : .orderedDescending }
                return PGValueOrder.codePoints(left, right)
            case (.some, nil): return .orderedAscending
            case (nil, .some): return .orderedDescending
            case (nil, nil): return PGValueOrder.codePoints(left, right)
            }
        default:
            return PostgresDialect.valueSemantics.compare(lhs, rhs, type: type)
        }
    }

    /// A TIMETZ's text ("10:30:00+02", "23:59:59.5-07:30") as the second of the day in UTC it names and its offset east
    /// of UTC in seconds; nil for text that isn't one.
    static func timeWithTimeZone(_ text: String) -> (utc: Double, offset: Int)? {
        let value = text.trimmingCharacters(in: .whitespaces)
        guard let sign = value.lastIndex(where: { $0 == "+" || $0 == "-" }), sign > value.startIndex else { return nil }
        let clock = value[..<sign].split(separator: ":", omittingEmptySubsequences: false)
        let zone = value[value.index(after: sign)...].split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(clock.count), (1...3).contains(zone.count), let hours = Int(clock[0]), let minutes = Int(clock[1]),
              let seconds = clock.count > 2 ? Double(clock[2]) : 0, zone.allSatisfy({ Int($0) != nil }) else { return nil }
        let zoneParts = zone.compactMap { Int($0) }
        let zoneSeconds = zoneParts[0] * 3600 + (zoneParts.count > 1 ? zoneParts[1] * 60 : 0) + (zoneParts.count > 2 ? zoneParts[2] : 0)
        let offset = value[sign] == "-" ? -zoneSeconds : zoneSeconds
        let local = Double(hours * 3600 + minutes * 60) + seconds
        return (local - Double(offset), offset)
    }

    // MARK: Checking

    /// Why `text` can't be a value of `type`, by Redshift's rules; nil when it may be (the server has the last word).
    public func problem(with text: String, for type: RelationalColumnType) -> String? {
        if text.unicodeScalars.contains("\u{0}") { return "Amazon Redshift text can’t hold the NUL character (U+0000)." }
        switch Self.kind(of: type) {
        case .integer(let name):
            return Self.integerProblem(text, name: name)
        case .decimal(let precision, let scale):
            return Self.decimalProblem(text, precision: precision, scale: scale)
        case .varchar(let length):
            return Self.lengthProblem(text, limit: length ?? Self.defaultVarcharLength, typeName: type.name)
        case .character(let length):
            // BPCHAR is CHAR(256); CHAR without a length is CHAR(1).
            let limit = length ?? (RedshiftLiterals.baseTypeName(type.name) == "bpchar" ? 256 : 1)
            return Self.characterProblem(text, limit: limit, typeName: type.name)
        case .varbyte(let length):
            return Self.varbyteProblem(text, limit: length ?? Self.defaultVarbyteLength, typeName: type.name)
        case .superValue:
            return Self.jsonProblem(text).map { "That isn’t JSON, which a SUPER column takes: \($0). Text goes in double quotes." }
        case .geometry, .geography:
            return Self.shapeProblem(text)
        case .hllSketch:
            return Self.sketchProblem(text)
        default:
            return PostgresDialect.valueSemantics.problem(with: text, for: type)
        }
    }

    /// The whole numbers each integer type holds.
    private static let integerRanges: [String: (String, String)] = [
        "smallint": ("-32768", "32767"), "integer": ("-2147483648", "2147483647"), "bigint": ("-9223372036854775808", "9223372036854775807"),
    ]

    /// Decimal digits with a sign and spaces around them; not `0x1F` or `1_000`, which Redshift doesn't read.
    static func integerProblem(_ text: String, name: String) -> String? {
        guard let value = RelationalDecimalText(text, integerOnly: true), value.kind == .finite else { return "“\(text)” isn’t a whole number." }
        if let (low, high) = integerRanges[name], let minimum = RelationalDecimalText(low), let maximum = RelationalDecimalText(high),
           value < minimum || maximum < value {
            return "“\(text)” is out of range for \(name), which holds \(low) to \(high)."
        }
        return nil
    }

    /// A number in decimal digits that fits the precision and scale (a longer fraction is rounded); not the
    /// infinities, which DECIMAL doesn't hold.
    static func decimalProblem(_ text: String, precision: Int?, scale: Int?) -> String? {
        guard let value = RelationalDecimalText(text) else { return "“\(text)” isn’t a number." }
        if value.kind == .positiveInfinity || value.kind == .negativeInfinity { return "DECIMAL can’t hold infinity." }
        guard let precision, value.kind == .finite else { return nil }
        let scale = scale ?? 0
        guard !value.fits(precision: precision, scale: scale) else { return nil }
        let room = precision - scale
        if room <= 0 { return "“\(text)” is too big for numeric(\(precision),\(scale)): it holds numbers under 1e\(room)." }
        return "“\(text)” is too big for numeric(\(precision),\(scale)), which holds up to \(room) digit\(room == 1 ? "" : "s") before the decimal point."
    }

    /// Text over `limit` bytes of UTF-8, which is how CHAR and VARCHAR count their length, unless all it has past them
    /// is spaces, which Redshift drops.
    static func lengthProblem(_ text: String, limit: Int, typeName: String) -> String? {
        let bytes = text.utf8
        guard bytes.count > limit, bytes.dropFirst(limit).contains(where: { $0 != UInt8(ascii: " ") }) else { return nil }
        return "That’s \(TransferText.number(bytes.count)) bytes, but \(typeName) holds \(TransferText.number(limit)): Amazon Redshift counts its "
            + "length in bytes."
    }

    /// CHAR holds single-byte characters only, as many as its length.
    static func characterProblem(_ text: String, limit: Int, typeName: String) -> String? {
        if let wide = text.unicodeScalars.first(where: { !$0.isASCII }) {
            return "Amazon Redshift’s CHAR holds single-byte characters only, and “\(Character(wide))” isn’t one. A VARCHAR column takes it."
        }
        return lengthProblem(text, limit: limit, typeName: typeName)
    }

    /// VARBYTE's hex: two digits a byte, as many bytes as the column holds.
    static func varbyteProblem(_ text: String, limit: Int, typeName: String) -> String? {
        guard text.isEmpty || RedshiftLiterals.isHex(text) else {
            return "That isn’t hex, which a VARBYTE column takes: two digits from 0 to 9 and a to f for each byte."
        }
        let bytes = text.utf8.count / 2
        return bytes > limit ? "That’s \(TransferText.number(bytes)) bytes, but \(typeName) holds \(TransferText.number(limit))." : nil
    }

    /// What's wrong with text as JSON, as SUPER's `JSON_PARSE` and a sparse HLLSKETCH read it, and where: "… (line 1,
    /// column 1)"; nil for JSON.
    static func jsonProblem(_ text: String) -> String? {
        do {
            _ = try RelationalJSONParser.parse(text)
            return nil
        } catch {
            return "\(error.message) (line \(error.line), column \(error.column))"
        }
    }

    /// A shape as hex EWKB, or as WKT with or without its SRID.
    static func shapeProblem(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if RedshiftLiterals.isHex(trimmed) {
            return RedshiftSpatialText.text(ofHex: trimmed) == nil ? "That hex isn’t a shape’s EWKB." : nil
        }
        if RedshiftSpatialText.looksLikeText(trimmed) { return nil }
        return "“\(text)” isn’t a shape: write it as WKT, like POINT(1 2), or with its SRID, like SRID=4326;POINT(1 2)."
    }

    /// A sparse sketch's JSON, or a dense one's Base64.
    static func sketchProblem(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") { return jsonProblem(trimmed).map { "That isn’t a sketch’s JSON: \($0)." } }
        let isBase64 = !trimmed.isEmpty && trimmed.utf8.count % 4 == 0 && trimmed.unicodeScalars.allSatisfy { scalar in
            ("0"..."9").contains(scalar) || ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar) || "+/=".unicodeScalars.contains(scalar)
        }
        return isBase64 ? nil : "That isn’t an HLLSKETCH: a sketch is JSON, as Redshift shows a sparse one, or Base64, as it shows a dense one."
    }

    // MARK: Editing

    /// SUPER laid out to read; GEOMETRY and GEOGRAPHY as EWKT; floating point with the fewest digits that read back
    /// as the same number; everything else as it is ("" for NULL).
    public func editingText(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "" }
        switch Self.kind(of: type) {
        case .superValue: return PGValues.prettyJSON(text)
        case .geometry, .geography: return RedshiftSpatialText.text(ofHex: text) ?? text
        case .real: return Self.shortest(text, isReal: true)
        case .doublePrecision: return Self.shortest(text, isReal: false)
        default: return text
        }
    }

    /// The bytes of VARBYTE's hex text, with or without `0x` or `\x` before it; nil for text that isn't hex.
    public func bytes(of text: String, type: RelationalColumnType) -> Data? {
        Self.hexBytes(text)
    }

    /// Bytes as VARBYTE's text: lower-case hex without a prefix, as Redshift writes it and `FROM_HEX` reads it.
    public func text(ofBytes data: Data, type: RelationalColumnType) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// The bytes hex text writes, with or without `0x` or `\x` before it; empty text is no bytes. Nil for anything else.
    static func hexBytes(_ text: String) -> Data? {
        var digits = Substring(text)
        if digits.hasPrefix("0x") || digits.hasPrefix("0X") || digits.hasPrefix("\\x") { digits = digits.dropFirst(2) }
        let scalars = Array(digits.unicodeScalars)
        guard scalars.count % 2 == 0 else { return nil }
        var data = Data(capacity: scalars.count / 2)
        var index = 0
        while index < scalars.count {
            guard let high = hexValue(scalars[index]), let low = hexValue(scalars[index + 1]) else { return nil }
            data.append(high << 4 | low)
            index += 2
        }
        return data
    }

    private static func hexValue(_ scalar: Unicode.Scalar) -> UInt8? {
        switch scalar {
        case "0"..."9": UInt8(scalar.value - 48)
        case "a"..."f": UInt8(scalar.value - 87)
        case "A"..."F": UInt8(scalar.value - 55)
        default: nil
        }
    }
}
