/// A Node.js program on the official `mongodb` package: CommonJS `require`, async/await, `for await`
/// over the cursor, and the client closed in `finally`.
///
/// Values keep their exact BSON types with the driver's own classes. A JavaScript number is sent
/// as an Int32 when it's a whole number, so an Int32 is a bare `5` and a whole-number Double is
/// `new Double(5)`; Int64 and Decimal128 are built from their digits, so no digit is rounded. A
/// document whose field order an object literal would change (JavaScript puts integer-like names
/// such as `"2"` first) is a `Map`, which the driver sends in its own order.
enum JavaScriptQueryCode {
    static let renderer = CodeRenderer(width: 80, indentUnit: "  ")

    static func program(_ query: QueryCodeQuery, connectionString: String) -> String {
        var writer = Writer()
        let statement = writer.cursorStatement(query)
        var imports = writer.imports
        imports.insert("MongoClient")

        var program = CodeProgram(renderer: renderer)
        program.statement("const " + .bracketed("{", imports.sorted().map(CodeLayout.text), "}", padded: true) + " = require(\"mongodb\");")
        program.line()
        program.line("async function main() {")
        program.line("const client = new MongoClient(" + string(connectionString) + ");", 1)
        program.line("try {", 1)
        program.line("const collection = client.db(" + string(query.namespace.database) + ").collection("
            + string(query.namespace.collection) + ");", 2)
        program.comments(writer.notes.commentLines(), marker: "//", 2)
        program.statement(statement, 2)
        program.line("for await (const document of cursor) {", 2)
        program.line("console.dir(document, { depth: null });", 3)
        program.line("}", 2)
        program.line("} finally {", 1)
        program.line("await client.close();", 2)
        program.line("}", 1)
        program.line("}")
        program.line()
        program.line("main().catch(console.error);")
        return program.text
    }

    struct Writer {
        /// Names the code takes from `mongodb`, besides `MongoClient`.
        var imports: Set<String> = []
        var notes = QueryCodeNotes()

        /// `const cursor = collection.find(filter, options);` or `….aggregate(pipeline, options);`.
        mutating func cursorStatement(_ query: QueryCodeQuery) -> CodeLayout {
            var arguments: [CodeLayout]
            var options: [(String, CodeLayout)] = []
            let method: String
            switch query.operation {
            case .find(let find):
                method = "find"
                arguments = [document(find.filter)]
                if let projection = find.projection { options.append(("projection", document(projection))) }
                if let sort = find.sort { options.append(("sort", self.sort(sort))) }
                if let skip = find.skip { options.append(("skip", .text(String(skip)))) }
                if let limit = find.limit { options.append(("limit", .text(String(limit)))) }
                if let hint = query.hint { options.append(("hint", value(hint.bsonValue))) }
                if let collation = query.collation { options.append(("collation", document(collation))) }
                if let allowDiskUse = query.allowDiskUse { options.append(("allowDiskUse", .text(String(allowDiskUse)))) }
            case .aggregate(let pipeline):
                method = "aggregate"
                arguments = [array(pipeline.map(BSONValue.document))]
                if let allowDiskUse = query.allowDiskUse { options.append(("allowDiskUse", .text(String(allowDiskUse)))) }
                if let collation = query.collation { options.append(("collation", document(collation))) }
                if let hint = query.hint { options.append(("hint", value(hint.bsonValue))) }
            }
            if let maxTimeMS = query.maxTimeMS { options.append(("maxTimeMS", .text(String(maxTimeMS)))) }
            if let comment = query.comment { options.append(("comment", .text(JavaScriptQueryCode.string(comment)))) }
            if !options.isEmpty {
                arguments.append(.bracketed("{", options.map { $0.0 + ": " + $0.1 }, "}", padded: true))
            }
            return "const cursor = collection." + method + "(" + JavaScriptQueryCode.arguments(arguments) + ");"
        }

        /// The driver sends every numeric sort direction as 1 or -1, so that's how they're written.
        private mutating func sort(_ sort: BSONDocument) -> CodeLayout {
            var directions = BSONDocument()
            for element in sort {
                let number: Double? = switch element.value {
                case .int64(let int): Double(int)
                case .double(let double): double
                case .decimal128(let decimal): Double(decimal.description)
                default: nil
                }
                if let number, number == 1 || number == -1 {
                    notes.add("The Node.js driver sends sort directions as 1 or -1, so they're written that way.")
                    directions.append(element.key, .int32(number == 1 ? 1 : -1))
                } else {
                    directions.append(element.key, element.value)
                }
            }
            return document(directions)
        }

        mutating func value(_ value: BSONValue) -> CodeLayout {
            switch value {
            case .double(let double): return .text(self.double(double))
            case .string(let string): return .text(JavaScriptQueryCode.string(string))
            case .document(let document): return self.document(document)
            case .array(let elements): return array(elements)
            case .binary(let binary):
                if let uuid = QueryCodeText.uuidText(binary) {
                    imports.insert("UUID")
                    return .text("new UUID(\"\(uuid)\")")
                }
                imports.insert("Binary")
                return .text("Binary.createFromBase64(\"\(QueryCodeText.base64(binary))\", \(binary.subtype))")
            case .undefined:
                notes.add("The Node.js driver can't send BSON undefined, so it's written as null.")
                return .text("null")
            case .objectId(let id):
                imports.insert("ObjectId")
                return .text("new ObjectId(\"\(id.hex)\")")
            case .bool(let bool): return .text(String(bool))
            case .date(let date):
                if let iso = date.iso8601String { return .text("new Date(\"\(iso)\")") }
                return .text("new Date(\(date.millisecondsSinceEpoch))")
            case .null: return .text("null")
            case .regex(let regex):
                imports.insert("BSONRegExp")
                let options = regex.options.isEmpty ? "" : ", " + JavaScriptQueryCode.string(regex.options)
                return .text("new BSONRegExp(" + JavaScriptQueryCode.string(regex.pattern) + options + ")")
            case .dbPointer(let namespace, let id):
                notes.add("The Node.js driver can't send a BSON DBPointer, so it's written as a DBRef document ({ $ref, $id }).")
                return self.document(["$ref": .string(namespace), "$id": .objectId(id)])
            case .javascript(let code):
                imports.insert("Code")
                return .text("new Code(" + JavaScriptQueryCode.string(code) + ")")
            case .symbol(let symbol):
                imports.insert("BSONSymbol")
                return .text("new BSONSymbol(" + JavaScriptQueryCode.string(symbol) + ")")
            case .javascriptWithScope(let code, let scope):
                imports.insert("Code")
                return "new Code(" + JavaScriptQueryCode.string(code) + ", " + document(scope) + ")"
            case .int32(let int): return .text(String(int))
            case .timestamp(let timestamp):
                imports.insert("Timestamp")
                return .text("new Timestamp({ t: \(timestamp.seconds), i: \(timestamp.increment) })")
            case .int64(let int):
                imports.insert("Long")
                return .text("Long.fromString(\"\(int)\")")
            case .decimal128(let decimal):
                imports.insert("Decimal128")
                return .text("Decimal128.fromString(\"\(decimal)\")")
            case .minKey:
                imports.insert("MinKey")
                return .text("new MinKey()")
            case .maxKey:
                imports.insert("MaxKey")
                return .text("new MaxKey()")
            }
        }

        /// The driver sends a whole JavaScript number as an Int32, so a whole-number Double is
        /// `new Double(…)`; any other double is already a Double.
        private mutating func double(_ double: Double) -> String {
            if double.isNaN { return "NaN" }
            if double.isInfinite { return double < 0 ? "-Infinity" : "Infinity" }
            guard QueryCodeText.isWholeNumber(double) else { return QueryCodeText.doubleLiteral(double) }
            imports.insert("Double")
            return "new Double(" + QueryCodeText.wholeNumberText(double) + ")"
        }

        mutating func document(_ document: BSONDocument) -> CodeLayout {
            if QueryCodeText.hasRepeatedNames(document) {
                notes.add("A document repeats a field name; JavaScript keeps only the last value.")
            }
            if JavaScriptQueryCode.objectReorders(document.keys) {
                let pairs = document.map { "[" + JavaScriptQueryCode.string($0.key) + ", " + value($0.value) + "]" }
                return "new Map(" + .bracketed("[", pairs, "]") + ")"
            }
            return .bracketed("{", document.map { JavaScriptQueryCode.key($0.key) + ": " + value($0.value) }, "}", padded: true)
        }

        mutating func array(_ elements: [BSONValue]) -> CodeLayout {
            var items: [CodeLayout] = []
            for element in elements { items.append(value(element)) }
            return .bracketed("[", items, "]")
        }
    }

    /// Call arguments: on one line when they fit; otherwise one argument alone is laid out in
    /// place, and several go one per line.
    static func arguments(_ arguments: [CodeLayout]) -> CodeLayout {
        guard arguments.count > 1 else { return arguments.first ?? .empty }
        return .group(.concat([.nest(1, .concat([.softLine, .separated(arguments)])), .softLine]))
    }

    /// Whether an object literal with these names would list them in another order: JavaScript
    /// puts names that are array indexes (`"0"`, `"42"`) first, in numeric order.
    static func objectReorders(_ names: [String]) -> Bool {
        let indexes = names.compactMap(arrayIndex)
        guard !indexes.isEmpty else { return false }
        let jsOrder = names.filter { arrayIndex($0) != nil }.sorted { arrayIndex($0)! < arrayIndex($1)! }
            + names.filter { arrayIndex($0) == nil }
        return jsOrder != names
    }

    /// The value of a canonical array index (`0` to 2³² − 2, no leading zeros), which JavaScript
    /// orders before other property names.
    private static func arrayIndex(_ name: String) -> UInt32? {
        guard let value = UInt32(name), value < UInt32.max, String(value) == name else { return nil }
        return value
    }

    /// A bare identifier when the name is one, quoted otherwise. `__proto__` is computed: as a
    /// plain or quoted name it would set the object's prototype instead of a field.
    static func key(_ name: String) -> String {
        if name == "__proto__" { return "[\"__proto__\"]" }
        return ShellSyntaxFormatter.isIdentifier(name) ? name : string(name)
    }

    /// A double-quoted string: quotes, backslashes, control and invisible characters escaped,
    /// other text as it is.
    static func string(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{08}": result += "\\b"
            case "\u{0C}": result += "\\f"
            default:
                if QueryCodeText.needsEscape(scalar) {
                    result += QueryCodeText.utf16Escape(scalar)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }
}
