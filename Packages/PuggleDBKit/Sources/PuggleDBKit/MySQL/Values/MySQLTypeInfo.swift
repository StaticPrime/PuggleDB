import Foundation

/// A MySQL type as PuggleDB reads it: from a result column’s definition, from a type name as the catalog writes it
/// ("int unsigned", "varchar(255)", "enum('a','b')"), or from a shared column type made from either. It gives the name as
/// MySQL writes it, the shared category, and the wire description PuggleDB keeps in `nativeID`
/// ("mysql:<type>,<flags>,<collation>,<length>,<decimals>", what the server would send with no character set
/// conversion).
struct MySQLTypeInfo: Hashable, Sendable {
    /// The kinds of type.
    enum Kind: Hashable, Sendable {
        /// TINYINT, SMALLINT, MEDIUMINT, INT and BIGINT.
        case tinyint, smallint, mediumint, int, bigint
        /// DECIMAL, FLOAT and DOUBLE.
        case decimal, float, double
        /// BIT(n).
        case bit
        /// DATE, DATETIME, TIMESTAMP, TIME and YEAR.
        case date, datetime, timestamp, time, year
        /// CHAR, VARCHAR, BINARY and VARBINARY.
        case char, varchar, binary, varbinary
        /// The TEXT types.
        case tinytext, text, mediumtext, longtext
        /// The BLOB types.
        case tinyblob, blob, mediumblob, longblob
        /// ENUM and SET.
        case enumeration, set
        /// JSON.
        case json
        /// A spatial type, by its name: "geometry", "point", "polygon"…
        case spatial(String)
        /// VECTOR (MySQL 9).
        case vector
        /// NULL’s own type, for a column of NULL.
        case null
        /// Another kind’s boolean, for values handed over from elsewhere.
        case boolean
        /// A type PuggleDB doesn’t know, by its name.
        case unknown(String)
    }

    /// What kind of type it is.
    var kind: Kind
    /// UNSIGNED (ZEROFILL implies it).
    var isUnsigned = false
    /// ZEROFILL: integers shown zero-padded to their width.
    var isZerofill = false
    /// CHAR, VARCHAR, BINARY and VARBINARY’s length (characters or bytes), BIT’s width, VECTOR’s dimensions, DECIMAL’s
    /// precision, FLOAT(M,D)’s and DOUBLE(M,D)’s M, and an integer’s display width when it shows (ZEROFILL, or
    /// TINYINT(1)).
    var length: Int?
    /// DECIMAL’s, FLOAT(M,D)’s and DOUBLE(M,D)’s digits after the point; DATETIME’s, TIMESTAMP’s and TIME’s fractional
    /// digits.
    var scale: Int?
    /// ENUM’s and SET’s labels in order, when known.
    var labels: [String]?
    /// The collation (63 for binary data); nil when unknown.
    var collationID: UInt16?
    /// A text type with a binary collation (`_bin`), which compares by character code.
    var hasBinaryCollation = false
    /// The type only MariaDB has ("uuid", "inet4", "inet6"), as its extended metadata names it; nil for others.
    var mariaDBName: String?
    /// The type name and format a MariaDB result column’s extended metadata gives ("vector", "json"), kept in `nativeID`
    /// so the type reads the same from it; nil for others.
    var mariaDBMetadata: MariaDBMetadata?
    struct MariaDBMetadata: Hashable, Sendable {
        var typeName: String?
        var format: String?
    }
    /// The wire type the server sends for the type.
    var wireType: MySQLFieldType
    /// The column flags the server sends for it.
    var flags: MySQLColumnFlags
    /// The column length the server sends for it, in bytes.
    var wireLength: UInt32
    /// The decimals the server sends for it (31 when they aren’t fixed).
    var decimals: UInt8

    // MARK: From a column definition

    /// The type of a result column, from its definition.
    init(column: MySQLColumnDefinition) {
        wireType = column.type
        flags = column.flags
        wireLength = column.columnLength
        decimals = column.decimals
        collationID = column.characterSetID
        let isBinaryData = column.characterSetID == MySQLCharacterSet.binaryID
        let length = Int(column.columnLength)
        let fixedDecimals = column.decimals < 31 ? Int(column.decimals) : nil
        let perCharacter = Swift.max(MySQLCharacterSet.with(id: column.characterSetID)?.maxBytesPerCharacter ?? 4, 1)
        isUnsigned = column.flags.contains(.unsigned)
        isZerofill = column.flags.contains(.zerofill)
        kind = .unknown("")
        if column.flags.contains(.enumeration) || column.type == .enumeration {
            kind = .enumeration
        } else if column.flags.contains(.set) || column.type == .set {
            kind = .set
        } else {
            switch column.type {
            case .tiny:
                kind = .tinyint
                self.length = isZerofill || length == 1 ? length : nil
            case .short, .int24, .long, .longLong:
                kind = [.short: .smallint, .int24: .mediumint, .long: .int][column.type] ?? .bigint
                self.length = isZerofill ? length : nil
            case .decimal, .newDecimal:
                kind = .decimal
                let scale = fixedDecimals ?? 0
                self.length = Swift.max(length - (scale > 0 ? 1 : 0) - (isUnsigned || length == 0 ? 0 : 1), 1)
                self.scale = scale
            case .float, .double:
                kind = column.type == .float ? .float : .double
                if let fixedDecimals {
                    self.length = length
                    scale = fixedDecimals
                }
            case .null:
                kind = .null
            case .timestamp, .timestamp2, .dateTime, .dateTime2, .time, .time2:
                kind = [.timestamp: .timestamp, .timestamp2: .timestamp, .time: .time, .time2: .time][column.type] ?? .datetime
                if let fixedDecimals, fixedDecimals > 0 { scale = Swift.min(fixedDecimals, 6) }
            case .date, .newDate:
                kind = .date
            case .year:
                kind = .year
            case .varchar, .varString:
                kind = isBinaryData ? .varbinary : .varchar
                self.length = isBinaryData ? length : length / perCharacter
            case .string:
                kind = isBinaryData ? .binary : .char
                self.length = isBinaryData ? length : length / perCharacter
            case .bit:
                kind = .bit
                self.length = length
            case .json:
                kind = .json
            case .geometry:
                kind = .spatial("geometry")
            case .vector:
                kind = .vector
                self.length = length / 4
            case .tinyBlob:
                kind = isBinaryData ? .tinyblob : .tinytext
            case .mediumBlob:
                kind = isBinaryData ? .mediumblob : .mediumtext
            case .longBlob:
                kind = isBinaryData ? .longblob : .longtext
            case .blob:
                let size = isBinaryData ? length : length / perCharacter
                switch size {
                case ...255: kind = isBinaryData ? .tinyblob : .tinytext
                case ...65_535: kind = isBinaryData ? .blob : .text
                case ...16_777_215: kind = isBinaryData ? .mediumblob : .mediumtext
                default: kind = isBinaryData ? .longblob : .longtext
                }
            case .enumeration:
                kind = .enumeration
            case .set:
                kind = .set
            case .typedArray, .invalid, .bool:
                kind = .unknown("type \(column.type.rawValue)")
            }
        }
        // MariaDB names its own types in its extended metadata: JSON (a LONGTEXT), vectors (bytes), UUID and addresses (text).
        if column.mariaDBTypeName != nil || column.mariaDBFormat != nil { mariaDBMetadata = MariaDBMetadata(typeName: column.mariaDBTypeName, format: column.mariaDBFormat) }
        if column.mariaDBFormat?.lowercased() == "json" { kind = .json }
        if let name = column.mariaDBTypeName?.lowercased() {
            if name == "vector" {
                kind = .vector
                self.length = length / 4
            } else if MariaDBTypes.category(of: name) != nil {
                mariaDBName = name
            }
        }
        hasBinaryCollation = isText && !isBinaryData && (column.flags.contains(.binary) || MySQLCharacterSet.with(id: column.characterSetID)?.comparesByCode == true)
    }

    /// The column definition a `nativeID` describes; nil for one PuggleDB didn’t write.
    static func column(fromNativeID nativeID: String) -> MySQLColumnDefinition? {
        guard nativeID.hasPrefix("mysql:") else { return nil }
        let fields = nativeID.dropFirst(6).split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == 5 || fields.count == 7, let typeByte = UInt8(fields[0]), let type = MySQLFieldType(rawValue: typeByte), let flags = UInt16(fields[1]),
              let collation = UInt16(fields[2]), let length = UInt32(fields[3]), let decimals = UInt8(fields[4]) else { return nil }
        var column = MySQLColumnDefinition(name: "", characterSetID: collation, columnLength: length, type: type, flags: MySQLColumnFlags(rawValue: flags),
                                           decimals: decimals)
        if fields.count == 7 {
            // A MariaDB result column’s extended metadata.
            column.mariaDBTypeName = fields[5].isEmpty ? nil : String(fields[5])
            column.mariaDBFormat = fields[6].isEmpty ? nil : String(fields[6])
        }
        return column
    }

    /// The `nativeID` that describes the type.
    var nativeID: String {
        let id = "mysql:\(wireType.rawValue),\(flags.rawValue),\(collationID ?? MySQLCharacterSet.binaryID),\(wireLength),\(decimals)"
        guard let mariaDBMetadata else { return id }
        return id + ",\(mariaDBMetadata.typeName ?? ""),\(mariaDBMetadata.format ?? "")"
    }

    // MARK: From a shared column type

    /// The type a shared column type describes: another kind’s boolean as a boolean, else from its `nativeID` when
    /// PuggleDB wrote it (with the labels and spatial type its name adds), else from its name, else from its category
    /// (a type another kind named).
    init(columnType: RelationalColumnType) {
        if columnType.category == .boolean {
            // No MySQL type has the category, so it’s another kind’s boolean (whose name may read as TINYINT(1)).
            self.init(kind: .boolean)
        } else if let column = MySQLTypeInfo.column(fromNativeID: columnType.nativeID) {
            self.init(column: column)
            if let named = MySQLTypeInfo(typeName: columnType.name) {
                switch (kind, named.kind) {
                case (.enumeration, .enumeration), (.set, .set): labels = named.labels
                case (.spatial, .spatial(let name)): kind = .spatial(name)
                default: break
                }
            }
        } else if let named = MySQLTypeInfo(typeName: columnType.name) {
            self = named
        } else {
            self.init(category: columnType.category, name: columnType.name)
        }
        if kind == .enumeration, labels == nil { labels = columnType.enumLabels }
    }

    /// The MySQL type closest to a category, for a type another kind named.
    init(category: RelationalValueCategory, name: String) {
        switch category {
        case .boolean: self.init(kind: .boolean)
        case .integer: self.init(kind: .bigint)
        case .decimal, .money: self.init(kind: .decimal)
        case .floatingPoint: self.init(kind: .double)
        case .binary: self.init(kind: .longblob)
        case .json: self.init(kind: .json)
        case .date: self.init(kind: .date)
        case .time: self.init(kind: .time, scale: 6)
        case .timestamp, .timestampWithTimeZone: self.init(kind: .datetime, scale: 6)
        case .bitString: self.init(kind: .bit, length: 64)
        case .spatial: self.init(kind: .spatial("geometry"))
        case .vector: self.init(kind: .vector)
        case .enumeration: self.init(kind: .enumeration)
        case .text, .xml, .uuid: self.init(kind: .longtext)
        default: self.init(kind: .unknown(name))
        }
    }

    // MARK: From a name

    /// A type with the wire description the server would give it.
    init(kind: Kind, isUnsigned: Bool = false, isZerofill: Bool = false, length: Int? = nil, scale: Int? = nil, labels: [String]? = nil,
         collationID: UInt16? = nil, hasBinaryCollation: Bool = false) {
        self.kind = kind
        self.isUnsigned = isUnsigned || isZerofill
        self.isZerofill = isZerofill
        self.length = length
        self.scale = scale
        self.labels = labels
        self.hasBinaryCollation = hasBinaryCollation
        wireType = .varString
        flags = []
        wireLength = 0
        decimals = 0
        self.collationID = collationID
        describeWire()
    }

    /// The type a name says, as the catalog writes it (`int unsigned`, `varchar(255)`, `decimal(10,2)`,
    /// `enum('a','it''s')`, `datetime(6)`, `char(10) character set latin1`) or with MySQL’s other words for it
    /// (`integer`, `numeric`, `double precision`, `boolean`, `national varchar(10)`…), in the collation given (its
    /// name) or the one the name says; nil for a name that isn’t a MySQL type.
    init?(typeName: String, collation: String? = nil) {
        guard let parsed = MySQLTypeName(typeName) else { return nil }
        let arguments = parsed.arguments
        let first = arguments.first.flatMap { Int($0) }
        let second = arguments.count > 1 ? Int(arguments[1]) : nil
        var kind: Kind
        var length: Int?
        var scale: Int?
        var labels: [String]?
        var national = false
        switch parsed.base {
        case "tinyint", "int1": kind = .tinyint; length = first
        case "bool", "boolean": kind = .tinyint; length = 1
        case "smallint", "int2": kind = .smallint; length = first
        case "mediumint", "int3", "middleint": kind = .mediumint; length = first
        case "int", "integer", "int4": kind = .int; length = first
        case "bigint", "int8": kind = .bigint; length = first
        case "serial": kind = .bigint
        case "decimal", "dec", "numeric", "fixed":
            kind = .decimal
            length = first ?? 10
            scale = second ?? 0
        case "float":
            if let first, second == nil {
                kind = first <= 24 ? .float : .double
            } else {
                kind = .float
                length = second == nil ? nil : first
                scale = second
            }
        case "float4": kind = .float
        case "double", "double precision", "real", "float8":
            kind = .double
            length = second == nil ? nil : first
            scale = second
        case "bit": kind = .bit; length = first ?? 1
        case "date": kind = .date
        case "datetime": kind = .datetime; scale = first
        case "timestamp": kind = .timestamp; scale = first
        case "time": kind = .time; scale = first
        case "year": kind = .year
        case "char", "character": kind = .char; length = first ?? 1
        case "nchar", "national char", "national character": kind = .char; length = first ?? 1; national = true
        case "varchar", "character varying", "char varying", "varcharacter": kind = .varchar; length = first
        case "nvarchar", "national varchar", "national char varying", "national character varying", "nchar varchar", "nchar varying":
            kind = .varchar
            length = first
            national = true
        case "binary": kind = .binary; length = first ?? 1
        case "varbinary": kind = .varbinary; length = first
        case "tinytext": kind = .tinytext
        case "text": kind = MySQLTypeInfo.textKind(holding: first, binary: false)
        case "mediumtext", "long", "long varchar": kind = .mediumtext
        case "longtext": kind = .longtext
        case "tinyblob": kind = .tinyblob
        case "blob": kind = MySQLTypeInfo.textKind(holding: first, binary: true)
        case "mediumblob", "long varbinary": kind = .mediumblob
        case "longblob": kind = .longblob
        case "enum": kind = .enumeration; labels = arguments
        case "set": kind = .set; labels = arguments
        case "json": kind = .json
        case "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon", "geometrycollection", "geomcollection":
            kind = .spatial(parsed.base)
        case "vector": kind = .vector; length = first ?? 2048
        default: return nil
        }
        if (kind == .enumeration || kind == .set) && labels?.isEmpty != false { labels = nil }
        if [.tinyint, .smallint, .mediumint, .int, .bigint].contains(kind), !parsed.isZerofill, !(kind == .tinyint && length == 1) { length = nil }
        if let current = scale, current == 0, [.datetime, .timestamp, .time].contains(kind) { scale = nil }

        // The collation: given, else as the name says, else the server’s default for text.
        var collationID: UInt16?
        var binaryCollation = false
        let isTextKind = [.char, .varchar, .tinytext, .text, .mediumtext, .longtext, .enumeration, .set].contains(kind)
        if isTextKind {
            var found: MySQLCharacterSet?
            if let collation, let named = MySQLCharacterSet.with(collation: collation) {
                found = named
            } else if let named = parsed.collation.flatMap(MySQLCharacterSet.with(collation:)) {
                found = named
            } else if let set = parsed.characterSet ?? (national ? "utf8mb3" : nil), let named = MySQLCharacterSet.defaultCollation(of: set) {
                found = named
            }
            if parsed.isBinaryText, let base = found ?? MySQLCharacterSet.with(id: MySQLCharacterSet.utf8mb4DefaultID) {
                found = MySQLCharacterSet.with(collation: base.name + "_bin") ?? found
                binaryCollation = true
            }
            collationID = found?.id ?? MySQLCharacterSet.utf8mb4DefaultID
            binaryCollation = binaryCollation || found?.comparesByCode == true
        }
        self.init(kind: kind, isUnsigned: parsed.isUnsigned || parsed.base == "serial", isZerofill: parsed.isZerofill, length: length, scale: scale,
                  labels: labels, collationID: collationID, hasBinaryCollation: binaryCollation)
    }

    /// The smallest TEXT (or BLOB) type that holds a length given in parentheses (`text(1000)` is TEXT).
    private static func textKind(holding length: Int?, binary: Bool) -> Kind {
        guard let length else { return binary ? .blob : .text }
        switch length {
        case ..<256: return binary ? .tinyblob : .tinytext
        case ..<65_536: return binary ? .blob : .text
        case ..<16_777_216: return binary ? .mediumblob : .mediumtext
        default: return binary ? .longblob : .longtext
        }
    }

    /// Fills in the wire type, flags, length and decimals the server sends for the type (with no character set
    /// conversion).
    private mutating func describeWire() {
        var flags: MySQLColumnFlags = []
        if isUnsigned { flags.insert(.unsigned) }
        if isZerofill { flags.insert(.zerofill) }
        let perCharacter = collationID.flatMap { MySQLCharacterSet.with(id: $0)?.maxBytesPerCharacter } ?? 4
        let fraction = scale.map { $0 > 0 ? $0 + 1 : 0 } ?? 0
        var collation = MySQLCharacterSet.binaryID
        switch kind {
        case .tinyint, .smallint, .mediumint, .int, .bigint, .boolean:
            let widths: [Kind: (signed: Int, unsigned: Int)] = [.tinyint: (4, 3), .boolean: (1, 1), .smallint: (6, 5), .mediumint: (9, 8), .int: (11, 10),
                                                                .bigint: (20, 20)]
            let width = widths[kind] ?? (20, 20)
            wireType = [.tinyint: .tiny, .boolean: .tiny, .smallint: .short, .mediumint: .int24, .int: .long][kind] ?? .longLong
            wireLength = UInt32(length ?? (isUnsigned ? width.unsigned : width.signed))
            flags.insert(.number)
        case .decimal:
            let precision = length ?? 10
            let digits = scale ?? 0
            wireType = .newDecimal
            wireLength = UInt32(precision + (digits > 0 ? 1 : 0) + (isUnsigned ? 0 : 1))
            decimals = UInt8(clamping: digits)
            flags.insert(.number)
        case .float, .double:
            wireType = kind == .float ? .float : .double
            if let length, let scale {
                wireLength = UInt32(length)
                decimals = UInt8(clamping: scale)
            } else {
                wireLength = kind == .float ? 12 : 22
                decimals = 31
            }
            flags.insert(.number)
        case .bit:
            wireType = .bit
            wireLength = UInt32(length ?? 1)
            flags.insert(.unsigned)
        case .date:
            wireType = .date
            wireLength = 10
            flags.insert(.binary)
        case .datetime, .timestamp:
            wireType = kind == .datetime ? .dateTime : .timestamp
            wireLength = UInt32(19 + fraction)
            decimals = UInt8(clamping: scale ?? 0)
            flags.insert(.binary)
        case .time:
            wireType = .time
            wireLength = UInt32(10 + fraction)
            decimals = UInt8(clamping: scale ?? 0)
            flags.insert(.binary)
        case .year:
            wireType = .year
            wireLength = 4
            flags.formUnion([.unsigned, .zerofill, .number])
        case .char, .varchar:
            wireType = kind == .char ? .string : .varString
            wireLength = UInt32(clamping: (length ?? 0) * perCharacter)
            collation = collationID ?? MySQLCharacterSet.utf8mb4DefaultID
        case .binary, .varbinary:
            wireType = kind == .binary ? .string : .varString
            wireLength = UInt32(clamping: length ?? 0)
            flags.insert(.binary)
        case .tinytext, .text, .mediumtext, .longtext:
            wireType = .blob
            wireLength = [.tinytext: 255, .text: 65_535, .mediumtext: 16_777_215][kind] ?? UInt32.max
            collation = collationID ?? MySQLCharacterSet.utf8mb4DefaultID
            flags.insert(.blob)
        case .tinyblob, .blob, .mediumblob, .longblob:
            wireType = .blob
            wireLength = [.tinyblob: 255, .blob: 65_535, .mediumblob: 16_777_215][kind] ?? UInt32.max
            flags.formUnion([.blob, .binary])
        case .enumeration, .set:
            wireType = .string
            let longest = kind == .enumeration ? (labels?.map(\.count).max() ?? 0) : (labels.map { $0.map(\.count).reduce(0, +) + Swift.max($0.count - 1, 0) } ?? 0)
            wireLength = UInt32(clamping: longest * perCharacter)
            collation = collationID ?? MySQLCharacterSet.utf8mb4DefaultID
            flags.insert(kind == .enumeration ? .enumeration : .set)
        case .json:
            wireType = .json
            wireLength = UInt32.max
            flags.formUnion([.blob, .binary])
        case .spatial:
            wireType = .geometry
            wireLength = UInt32.max
            flags.formUnion([.blob, .binary])
        case .vector:
            wireType = .vector
            wireLength = UInt32(clamping: (length ?? 2048) * 4)
            flags.insert(.binary)
        case .null:
            wireType = .null
            flags.formUnion([.binary, .number])
        case .unknown:
            wireType = .varString
            collation = MySQLCharacterSet.utf8mb4DefaultID
        }
        if hasBinaryCollation { flags.insert(.binary) }
        self.flags = flags
        collationID = collation
    }

    // MARK: What it is

    /// Text in a character set: CHAR, VARCHAR, the TEXT types, ENUM and SET.
    var isText: Bool {
        switch kind {
        case .char, .varchar, .tinytext, .text, .mediumtext, .longtext, .enumeration, .set: true
        default: false
        }
    }

    /// Bytes: BINARY, VARBINARY and the BLOB types.
    var isBinaryData: Bool {
        switch kind {
        case .binary, .varbinary, .tinyblob, .blob, .mediumblob, .longblob: true
        default: false
        }
    }

    /// The collation, when known.
    var characterSet: MySQLCharacterSet? {
        collationID.flatMap { MySQLCharacterSet.with(id: $0) }
    }

    /// The most a value can hold, in characters (CHAR, VARCHAR) or bytes (BINARY, VARBINARY, the TEXT and BLOB types);
    /// nil when there’s no limit PuggleDB checks.
    var capacity: Int? {
        switch kind {
        case .char, .varchar, .binary, .varbinary: length
        case .tinytext, .tinyblob: 255
        case .text, .blob: 65_535
        case .mediumtext, .mediumblob: 16_777_215
        case .longtext, .longblob: 4_294_967_295
        default: nil
        }
    }

    // MARK: Names

    /// The type’s name as MySQL writes it: "int unsigned", "tinyint(1)", "int(5) unsigned zerofill", "decimal(10,2)",
    /// "varchar(255)", "datetime(6)", "enum('a','b')", "point"; MariaDB’s own type’s name ("uuid", "inet6").
    var name: String { mariaDBName ?? ownName }

    /// The name of the type MySQL has.
    private var ownName: String {
        switch kind {
        case .tinyint: integerName("tinyint")
        case .smallint: integerName("smallint")
        case .mediumint: integerName("mediumint")
        case .int: integerName("int")
        case .bigint: integerName("bigint")
        case .boolean: "tinyint(1)"
        case .decimal: "decimal(\(length ?? 10),\(scale ?? 0))" + signs
        case .float, .double: (kind == .float ? "float" : "double") + (length.flatMap { m in scale.map { "(\(m),\($0))" } } ?? "") + signs
        case .bit: "bit(\(length ?? 1))"
        case .date: "date"
        case .datetime: "datetime" + fraction
        case .timestamp: "timestamp" + fraction
        case .time: "time" + fraction
        case .year: "year"
        case .char: "char(\(length ?? 1))"
        case .varchar: "varchar(\(length ?? 0))"
        case .binary: "binary(\(length ?? 1))"
        case .varbinary: "varbinary(\(length ?? 0))"
        case .tinytext: "tinytext"
        case .text: "text"
        case .mediumtext: "mediumtext"
        case .longtext: "longtext"
        case .tinyblob: "tinyblob"
        case .blob: "blob"
        case .mediumblob: "mediumblob"
        case .longblob: "longblob"
        case .enumeration: "enum" + labelList
        case .set: "set" + labelList
        case .json: "json"
        case .spatial(let name): name
        case .vector: length.map { "vector(\($0))" } ?? "vector"
        case .null: "null"
        case .unknown(let name): name
        }
    }

    /// The category the shared layer sorts, edits and writes values by.
    var category: RelationalValueCategory { mariaDBName.flatMap(MariaDBTypes.category(of:)) ?? ownCategory }

    /// The category of the type MySQL has.
    private var ownCategory: RelationalValueCategory {
        switch kind {
        case .tinyint, .smallint, .mediumint, .int, .bigint, .year: .integer
        case .boolean: .boolean
        case .decimal: .decimal
        case .float, .double: .floatingPoint
        case .bit: .bitString
        case .date: .date
        case .datetime, .timestamp: .timestamp
        case .time: .time
        case .char, .varchar, .tinytext, .text, .mediumtext, .longtext: .text
        case .binary, .varbinary, .tinyblob, .blob, .mediumblob, .longblob: .binary
        case .enumeration: .enumeration
        case .json: .json
        case .spatial: .spatial
        case .vector: .vector
        case .set, .null, .unknown: .other
        }
    }

    /// The shared column type.
    var columnType: RelationalColumnType {
        RelationalColumnType(name: name, category: category, enumLabels: kind == .enumeration ? labels : nil, nativeID: nativeID)
    }

    /// An integer type’s name: its display width only with ZEROFILL (or TINYINT(1)), as MySQL 8 writes it.
    private func integerName(_ base: String) -> String {
        if isZerofill { return base + (length.map { "(\($0))" } ?? "") + " unsigned zerofill" }
        if kind == .tinyint, length == 1 { return "tinyint(1)" + (isUnsigned ? " unsigned" : "") }
        return base + (isUnsigned ? " unsigned" : "")
    }

    /// " unsigned" and " zerofill" as the type has them.
    private var signs: String {
        (isUnsigned ? " unsigned" : "") + (isZerofill ? " zerofill" : "")
    }

    /// "(p)" for a type with fractional seconds.
    private var fraction: String {
        scale.map { $0 > 0 ? "(\($0))" : "" } ?? ""
    }

    /// "('a','b')" for ENUM and SET labels, written as MySQL writes them; "" when they aren’t known.
    private var labelList: String {
        guard let labels, !labels.isEmpty else { return "" }
        return "(" + labels.map(MySQLTypeName.quoted).joined(separator: ",") + ")"
    }
}

// MARK: Reading names

/// A type name split into its words, its parenthesized arguments and what follows: `decimal(10,2) unsigned zerofill`,
/// `enum('a','it''s')`, `varchar(20) character set latin1 collate latin1_bin`.
struct MySQLTypeName {
    /// The type’s words in lower case, spaces collapsed: "int", "double precision", "national varchar".
    var base: String
    /// What the parentheses hold, split at commas: numbers as written, labels unquoted.
    var arguments: [String]
    /// `unsigned` after the type.
    var isUnsigned = false
    /// `zerofill` after the type.
    var isZerofill = false
    /// `binary` after a text type (`char(10) binary`): the character set’s binary collation.
    var isBinaryText = false
    /// The character set named after the type (`character set latin1`).
    var characterSet: String?
    /// The collation named after the type (`collate latin1_bin`).
    var collation: String?

    /// The words that end a type’s name and start what follows it.
    private static let attributeWords: Set<String> = ["unsigned", "signed", "zerofill", "binary", "character", "charset", "collate", "ascii",
                                                      "unicode", "byte", "srid", "array", "not", "null", "default", "primary", "auto_increment"]

    /// The parts of a type name; nil for text that isn’t one.
    init?(_ text: String) {
        // Scalar by scalar, as MySQL reads it: a quote with a combining mark after it is still a quote.
        let characters = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars)
        var index = 0
        var words: [String] = []
        // The type’s words, up to its parentheses or an attribute. An attribute’s word starts a type when it comes first
        // (`binary(16)`, `character varying(10)`), and `character` goes on `national character`.
        while index < characters.count {
            while index < characters.count, characters[index].properties.isWhitespace { index += 1 }
            let start = index
            while index < characters.count, characters[index].properties.isAlphabetic || characters[index].properties.numericType != nil || characters[index] == "_" {
                index += 1
            }
            guard index > start else { break }
            let word = String(String.UnicodeScalarView(characters[start..<index])).lowercased()
            if !words.isEmpty, MySQLTypeName.attributeWords.contains(word), !(word == "character" && words == ["national"]) {
                index = start
                break
            }
            words.append(word)
            if index < characters.count, characters[index] == "(" { break }
        }
        guard !words.isEmpty else { return nil }
        base = words.joined(separator: " ")
        arguments = []
        while index < characters.count, characters[index].properties.isWhitespace { index += 1 }
        if index < characters.count, characters[index] == "(" {
            guard let (parts, end) = MySQLTypeName.arguments(characters, from: index + 1) else { return nil }
            arguments = parts
            index = end
        }
        // The attributes after it.
        let rest = String(String.UnicodeScalarView(characters[index...])).lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var position = 0
        while position < rest.count {
            let word = rest[position]
            switch word {
            case "unsigned": isUnsigned = true
            case "zerofill": isZerofill = true
            case "binary", "byte": isBinaryText = true
            case "ascii": characterSet = "latin1"
            case "unicode": characterSet = "ucs2"
            case "character", "charset":
                if word == "character", position + 1 < rest.count, rest[position + 1] == "set" { position += 1 }
                if position + 1 < rest.count {
                    characterSet = rest[position + 1]
                    position += 1
                }
            case "collate":
                if position + 1 < rest.count {
                    collation = rest[position + 1]
                    position += 1
                }
            default: break
            }
            position += 1
        }
    }

    /// The comma-separated arguments from just inside an opening parenthesis to its closing one, quotes honored, and
    /// the index after the closing parenthesis; nil when it never closes.
    private static func arguments(_ characters: [Unicode.Scalar], from start: Int) -> ([String], Int)? {
        var parts: [String] = []
        var current = ""
        var index = start
        var quoted = false
        while index < characters.count {
            let character = characters[index]
            if character == "'" || character == "\"" {
                guard let (text, end) = unquoted(characters, from: index) else { return nil }
                if !quoted, current.allSatisfy(\.isWhitespace) { current = "" }
                current += text
                quoted = true
                index = end
                continue
            }
            switch character {
            case ",":
                parts.append(quoted ? current : current.trimmingCharacters(in: .whitespaces))
                current = ""
                quoted = false
            case ")":
                parts.append(quoted ? current : current.trimmingCharacters(in: .whitespaces))
                return (parts.count == 1 && parts[0].isEmpty && !quoted ? [] : parts, index + 1)
            default:
                if !quoted { current.unicodeScalars.append(character) }
            }
            index += 1
        }
        return nil
    }

    /// A quoted label’s text (`''` and the backslash escapes MySQL writes read back) and the index after its closing
    /// quote.
    private static func unquoted(_ characters: [Unicode.Scalar], from start: Int) -> (String, Int)? {
        let quote = characters[start]
        var text = String.UnicodeScalarView()
        var index = start + 1
        while index < characters.count {
            let character = characters[index]
            if character == quote {
                if index + 1 < characters.count, characters[index + 1] == quote {
                    text.append(quote)
                    index += 2
                    continue
                }
                return (String(text), index + 1)
            }
            if character == "\\", index + 1 < characters.count {
                let next = characters[index + 1]
                switch next {
                case "n": text.append("\n")
                case "r": text.append("\r")
                case "t": text.append("\t")
                case "0": text.append("\0")
                case "Z": text.append("\u{1A}")
                default: text.append(next)
                }
                index += 2
                continue
            }
            text.append(character)
            index += 1
        }
        return nil
    }

    /// A label quoted as MySQL writes it in a type: quotes doubled, backslashes, line breaks and NUL escaped.
    static func quoted(_ label: String) -> String {
        MySQLQuoting.string(label, onOneLine: true)
    }
}
