/// A PHP program on the `mongodb/mongodb` library and the `mongodb` extension: the package autoloader,
/// `MongoDB\Client`, documents as arrays, the options as an array, and each result printed as
/// Extended JSON.
///
/// Values keep their exact BSON types: a PHP int is sent as an Int32 when it fits, so an Int64 is
/// `new Int64(…)`; a float is a Double; the extension's classes cover the rest. Its deprecated
/// types (undefined, symbol, DBPointer) can't be constructed, so they're read from Extended JSON.
/// A PHP array is sent as a BSON array when its keys are 0, 1, 2…, so an empty document, or one
/// whose fields are named that way, is an object (`(object) […]`).
enum PHPQueryCode {
    static let renderer = CodeRenderer(width: 100, indentUnit: "    ")

    static func program(_ query: QueryCodeQuery, connectionString: String) -> String {
        var writer = Writer()
        let statement = writer.cursorStatement(query)
        let imports = writer.imports.union(["MongoDB\\BSON\\Document", "MongoDB\\Client"])

        var program = CodeProgram(renderer: renderer)
        program.line("<?php")
        program.line()
        for name in imports.sorted() { program.line("use \(name);") }
        program.line()
        program.line("require __DIR__ . '/vendor/autoload.php';")
        program.line()
        program.line("$client = new Client(" + string(connectionString) + ");")
        program.line("$collection = $client->selectCollection(" + string(query.namespace.database) + ", "
            + string(query.namespace.collection) + ");")
        program.line()
        program.comments(writer.notes.commentLines(), marker: "//")
        program.statement(statement)
        program.line()
        program.line("foreach ($cursor as $document) {")
        program.line("echo Document::fromPHP($document)->toRelaxedExtendedJSON(), PHP_EOL;", 1)
        program.line("}")
        return program.text
    }

    struct Writer {
        /// Fully qualified names of the classes the code uses.
        var imports: Set<String> = []
        var notes = QueryCodeNotes()

        /// `$cursor = $collection->find($filter, [options]);` or `->aggregate(…)`.
        mutating func cursorStatement(_ query: QueryCodeQuery) -> CodeLayout {
            var arguments: [CodeLayout]
            var options: [(String, CodeLayout)] = []
            let method: String
            switch query.operation {
            case .find(let find):
                method = "find"
                if Self.hasEmptyName(.document(find.filter)) {
                    notes.add("The PHP driver refuses a find filter with an empty field name (\"\"), so this find fails until it's renamed.")
                }
                arguments = [document(find.filter, topLevel: true)]
                if let projection = find.projection { options.append(("projection", document(projection, topLevel: true))) }
                if let sort = find.sort { options.append(("sort", document(sort, topLevel: true))) }
                if let skip = find.skip { options.append(("skip", .text(String(skip)))) }
                if let limit = find.limit { options.append(("limit", .text(String(limit)))) }
                if let hint = query.hint { options.append(("hint", self.hint(hint))) }
                if let collation = query.collation { options.append(("collation", document(collation, topLevel: true))) }
                if let allowDiskUse = query.allowDiskUse { options.append(("allowDiskUse", .text(String(allowDiskUse)))) }
            case .aggregate(let pipeline):
                method = "aggregate"
                var stages: [CodeLayout] = []
                for stage in pipeline { stages.append(document(stage, topLevel: true)) }
                arguments = [.bracketed("[", stages, "]", trailingComma: true)]
                if let allowDiskUse = query.allowDiskUse { options.append(("allowDiskUse", .text(String(allowDiskUse)))) }
                if let collation = query.collation { options.append(("collation", document(collation, topLevel: true))) }
                if let hint = query.hint { options.append(("hint", self.hint(hint))) }
            }
            if let maxTimeMS = query.maxTimeMS { options.append(("maxTimeMS", .text(String(maxTimeMS)))) }
            if let comment = query.comment { options.append(("comment", .text(PHPQueryCode.string(comment)))) }
            if !options.isEmpty {
                arguments.append(.bracketed("[", options.map { PHPQueryCode.string($0.0) + " => " + $0.1 }, "]", trailingComma: true))
            }
            return "$cursor = $collection->" + method + "(" + PHPQueryCode.arguments(arguments) + ");"
        }

        private static func hasEmptyName(_ value: BSONValue) -> Bool {
            switch value {
            case .document(let document): document.contains { $0.key.isEmpty || hasEmptyName($0.value) }
            case .array(let elements): elements.contains(where: hasEmptyName)
            case .javascriptWithScope(_, let scope): hasEmptyName(.document(scope))
            default: false
            }
        }

        private mutating func hint(_ hint: QueryHint) -> CodeLayout {
            switch hint {
            case .indexName(let name): .text(PHPQueryCode.string(name))
            case .keyPattern(let pattern): document(pattern, topLevel: true)
            }
        }

        private mutating func use(_ name: String) -> String {
            imports.insert("MongoDB\\BSON\\" + name)
            return name
        }

        mutating func value(_ value: BSONValue) -> CodeLayout {
            switch value {
            case .double(let double):
                if double.isNaN { return .text("NAN") }
                if double.isInfinite { return .text(double < 0 ? "-INF" : "INF") }
                return .text(QueryCodeText.doubleLiteral(double))
            case .string(let string): return .text(PHPQueryCode.string(string))
            case .document(let document): return self.document(document, topLevel: false)
            case .array(let elements):
                var items: [CodeLayout] = []
                for element in elements { items.append(self.value(element)) }
                return .bracketed("[", items, "]", trailingComma: true)
            case .binary(let binary):
                let binaryClass = use("Binary")
                if binary.subtype == BSONBinary.uuidSubtype, binary.data.count == 16 {
                    return .text("new \(binaryClass)(hex2bin('\(QueryCodeText.hex(binary.data))'), Binary::TYPE_UUID)")
                }
                var subtype = binary.subtype
                // Binary throws for a UUID subtype (3, the old one, or 4) whose bytes aren't 16, and so does Document's
                // get() for one read from Extended JSON.
                if subtype == 0x03 || subtype == BSONBinary.uuidSubtype, binary.data.count != 16 {
                    notes.add("The PHP driver refuses a UUID (binary subtype 3 or 4) that isn't 16 bytes long, so it's written as subtype 0.")
                    subtype = 0x00
                }
                return .text("new \(binaryClass)(base64_decode('\(QueryCodeText.base64(binary))'), \(self.subtype(subtype)))")
            case .objectId(let id): return .text("new \(use("ObjectId"))('\(id.hex)')")
            case .bool(let bool): return .text(String(bool))
            case .date(let date):
                let dateClass = use("UTCDateTime")
                if let iso = date.iso8601String { return .text("new \(dateClass)(new DateTimeImmutable('\(iso)'))") }
                return .text("new \(dateClass)(\(date.millisecondsSinceEpoch))")
            case .null: return .text("null")
            case .regex(let regex):
                let options = regex.options.isEmpty ? "" : ", " + PHPQueryCode.string(regex.options)
                return .text("new \(use("Regex"))(" + PHPQueryCode.string(regex.pattern) + options + ")")
            case .javascript(let code): return .text("new \(use("Javascript"))(" + PHPQueryCode.string(code) + ")")
            case .javascriptWithScope(let code, let scope):
                return "new \(use("Javascript"))(" + PHPQueryCode.string(code) + ", " + document(scope, topLevel: true) + ")"
            case .int32(let int): return .text(String(int))
            case .timestamp(let timestamp):
                return .text("new \(use("Timestamp"))(increment: \(timestamp.increment), timestamp: \(timestamp.seconds))")
            case .int64(let int):
                // PHP reads -9223372036854775808 as a float (the minus comes after the number).
                let digits = int == .min ? "'\(int)'" : String(int)
                return .text("new \(use("Int64"))(\(digits))")
            case .decimal128(let decimal): return .text("new \(use("Decimal128"))('\(decimal)')")
            case .minKey: return .text("new \(use("MinKey"))()")
            case .maxKey: return .text("new \(use("MaxKey"))()")
            case .undefined, .symbol, .dbPointer:
                // No public constructor: read from Extended JSON, which gives the exact type.
                imports.insert("MongoDB\\BSON\\Document")
                let json = ExtendedJSON.canonicalString(["value": value])
                return .text("Document::fromJSON(" + PHPQueryCode.string(json) + ")->get('value')")
            }
        }

        private func subtype(_ subtype: UInt8) -> String {
            let names: [UInt8: String] = [
                0x00: "TYPE_GENERIC", 0x01: "TYPE_FUNCTION", 0x02: "TYPE_OLD_BINARY", 0x03: "TYPE_OLD_UUID", 0x04: "TYPE_UUID",
                0x05: "TYPE_MD5", 0x06: "TYPE_ENCRYPTED", 0x07: "TYPE_COLUMN", 0x08: "TYPE_SENSITIVE", 0x09: "TYPE_VECTOR",
                0x80: "TYPE_USER_DEFINED",
            ]
            return names[subtype].map { "Binary::" + $0 } ?? "0x" + QueryCodeText.hexDigits(subtype, width: 2, uppercase: true)
        }

        /// An array, or an object where an array would be sent as a BSON array: an empty document
        /// below the top level, or one whose field names are 0, 1, 2… in order. At the top level
        /// (a filter, an option) the library always sends a document.
        mutating func document(_ document: BSONDocument, topLevel: Bool) -> CodeLayout {
            if QueryCodeText.hasRepeatedNames(document) {
                notes.add("A document repeats a field name; a PHP array keeps only the last value.")
            }
            var items: [CodeLayout] = []
            for element in document {
                items.append(PHPQueryCode.string(element.key) + " => " + value(element.value))
            }
            let array = CodeLayout.bracketed("[", items, "]", trailingComma: true)
            let looksLikeList = document.keys.enumerated().allSatisfy { $0.element == String($0.offset) }
            return !topLevel && looksLikeList ? "(object) " + array : array
        }
    }

    /// Call arguments: on one line when they fit; otherwise one argument alone is laid out in
    /// place, and several go one per line with a trailing comma.
    static func arguments(_ arguments: [CodeLayout]) -> CodeLayout {
        guard arguments.count > 1 else { return arguments.first ?? .empty }
        return .group(.concat([.nest(1, .concat([.softLine, .separated(arguments, trailing: true)])), .softLine]))
    }

    /// A single-quoted string, where only `\` before `\` or `'` (or at the end) and `'` itself are
    /// escaped, so regular expressions read as written. A string with control or invisible
    /// characters is double-quoted instead, with `\$` so nothing is read as a variable.
    static func string(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        if !scalars.contains(where: QueryCodeText.needsEscape) {
            return "'" + singleQuotedBody(scalars) + "'"
        }
        var result = "\""
        for scalar in scalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "$": result += "\\$"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if QueryCodeText.needsEscape(scalar) {
                    result += "\\u{" + QueryCodeText.hexDigits(scalar.value, width: 4, uppercase: true) + "}"
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }

    /// The inside of a single-quoted PHP or Ruby string, which read `\\` as `\` and `\'` as `'`
    /// and leave any other backslash as it is.
    static func singleQuotedBody(_ scalars: [Unicode.Scalar]) -> String {
        var result = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            switch scalar {
            case "'": result.append(contentsOf: "\\'".unicodeScalars)
            case "\\":
                let next = index + 1 < scalars.count ? scalars[index + 1] : nil
                result.append(contentsOf: (next == nil || next == "\\" || next == "'" ? "\\\\" : "\\").unicodeScalars)
            default: result.append(scalar)
            }
        }
        return String(result)
    }
}
