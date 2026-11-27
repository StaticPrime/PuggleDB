/// A Java program on the synchronous driver (`org.mongodb:mongodb-driver-sync`): the client in
/// try-with-resources, documents as `org.bson.Document` built with `append`, the find's options as
/// `FindIterable` calls, and `forEach` printing each document as JSON.
///
/// Values keep their exact BSON types: `5` is an Integer (Int32), `5L` a Long (Int64), `5.0` a
/// Double; Decimal128 is parsed from its digits; dates are `Instant`s; and the deprecated types
/// have their own classes (`BsonUndefined`, `Symbol`, `BsonDbPointer`), so nothing is approximated.
enum JavaQueryCode {
    static let renderer = CodeRenderer(width: 100, indentUnit: "    ")
    /// Continuation lines are indented two levels, as Java code usually is.
    static let continuation = 2

    static func program(_ query: QueryCodeQuery, connectionString: String) -> String {
        var writer = Writer()
        var statements: [CodeLayout] = []
        switch query.operation {
        case .find(let find):
            statements.append("Document filter = " + writer.document(find.filter) + ";")
            statements.append(writer.cursor("collection.find(filter)", query: query, find: find))
        case .aggregate(let pipeline):
            writer.imports.formUnion(["java.util.Arrays", "java.util.List"])
            statements.append("List<Document> pipeline = " + writer.list(pipeline.map(BSONValue.document)) + ";")
            statements.append(writer.cursor("collection.aggregate(pipeline)", query: query, find: nil))
        }
        let imports = writer.imports.union([
            "com.mongodb.client.MongoClient", "com.mongodb.client.MongoClients", "com.mongodb.client.MongoCollection", "org.bson.Document",
        ])

        var program = CodeProgram(renderer: renderer)
        for name in imports.sorted() { program.line("import \(name);") }
        program.line()
        program.line("public class Main {")
        program.line("public static void main(String[] args) {", 1)
        program.line("try (MongoClient client = MongoClients.create(" + string(connectionString) + ")) {", 2)
        program.line("MongoCollection<Document> collection = client.getDatabase(" + string(query.namespace.database)
            + ").getCollection(" + string(query.namespace.collection) + ");", 3)
        program.comments(writer.notes.commentLines(), marker: "//", 3)
        for statement in statements { program.statement(statement, 3) }
        program.line("}", 2)
        program.line("}", 1)
        program.line("}")
        return program.text
    }

    struct Writer {
        /// Fully qualified names of the classes the code uses.
        var imports: Set<String> = []
        var notes = QueryCodeNotes()

        /// `receiver`, then one call per option, then `forEach` printing each document.
        mutating func cursor(_ receiver: String, query: QueryCodeQuery, find: QueryCodeQuery.Find?) -> CodeLayout {
            var calls: [CodeLayout] = []
            if let find {
                if let projection = find.projection { calls.append(".projection(" + document(projection) + ")") }
                if let sort = find.sort { calls.append(".sort(" + document(sort) + ")") }
                if let skip = find.skip { calls.append(.text(".skip(\(skip))")) }
                if let limit = find.limit { calls.append(.text(".limit(\(limit))")) }
                if let hint = query.hint { calls.append(self.hint(hint)) }
                if let collation = query.collation { calls.append(".collation(" + self.collation(collation) + ")") }
                if let allowDiskUse = query.allowDiskUse { calls.append(.text(".allowDiskUse(\(allowDiskUse))")) }
            } else {
                if let allowDiskUse = query.allowDiskUse { calls.append(.text(".allowDiskUse(\(allowDiskUse))")) }
                if let collation = query.collation { calls.append(".collation(" + self.collation(collation) + ")") }
                if let hint = query.hint { calls.append(self.hint(hint)) }
            }
            if let maxTimeMS = query.maxTimeMS {
                imports.insert("java.util.concurrent.TimeUnit")
                calls.append(.text(".maxTime(\(maxTimeMS), TimeUnit.MILLISECONDS)"))
            }
            if let comment = query.comment { calls.append(.text(".comment(" + JavaQueryCode.string(comment) + ")")) }
            calls.append(.text(".forEach(document -> System.out.println(document.toJson()));"))
            return JavaQueryCode.chain(.text(receiver), calls)
        }

        private mutating func hint(_ hint: QueryHint) -> CodeLayout {
            switch hint {
            case .indexName(let name): .text(".hintString(" + JavaQueryCode.string(name) + ")")
            case .keyPattern(let pattern): ".hint(" + document(pattern) + ")"
            }
        }

        /// `Collation.builder()…build()` with the collation's options.
        private mutating func collation(_ document: BSONDocument) -> CodeLayout {
            imports.insert("com.mongodb.client.model.Collation")
            let options = CollationOptions(document)
            if let note = options.note(driver: "The Java driver") { notes.add(note) }
            var calls: [CodeLayout] = []
            func call(_ name: String, _ argument: String) { calls.append(.text(".\(name)(\(argument))")) }
            if let locale = options.locale { call("locale", JavaQueryCode.string(locale)) }
            if let caseLevel = options.caseLevel { call("caseLevel", String(caseLevel)) }
            if let caseFirst = options.caseFirst {
                call("collationCaseFirst", enumConstant("CollationCaseFirst", caseFirst, ["upper": "UPPER", "lower": "LOWER", "off": "OFF"]))
            }
            if let strength = options.strength {
                imports.insert("com.mongodb.client.model.CollationStrength")
                let names = [1: "PRIMARY", 2: "SECONDARY", 3: "TERTIARY", 4: "QUATERNARY", 5: "IDENTICAL"]
                call("collationStrength", names[strength].map { "CollationStrength." + $0 } ?? "CollationStrength.fromInt(\(strength))")
            }
            if let numericOrdering = options.numericOrdering { call("numericOrdering", String(numericOrdering)) }
            if let alternate = options.alternate {
                call("collationAlternate", enumConstant("CollationAlternate", alternate, ["non-ignorable": "NON_IGNORABLE", "shifted": "SHIFTED"]))
            }
            if let maxVariable = options.maxVariable {
                call("collationMaxVariable", enumConstant("CollationMaxVariable", maxVariable, ["punct": "PUNCT", "space": "SPACE"]))
            }
            if let normalization = options.normalization { call("normalization", String(normalization)) }
            if let backwards = options.backwards { call("backwards", String(backwards)) }
            calls.append(.text(".build()"))
            return JavaQueryCode.chain(.text("Collation.builder()"), calls)
        }

        /// A constant of one of the driver's collation enums, or `fromString` for a value it doesn't
        /// name (which the driver then refuses, as the server would).
        private mutating func enumConstant(_ type: String, _ value: String, _ names: [String: String]) -> String {
            imports.insert("com.mongodb.client.model." + type)
            return names[value].map { type + "." + $0 } ?? type + ".fromString(" + JavaQueryCode.string(value) + ")"
        }

        mutating func value(_ value: BSONValue) -> CodeLayout {
            switch value {
            case .double(let double):
                if double.isNaN { return .text("Double.NaN") }
                if double.isInfinite { return .text(double < 0 ? "Double.NEGATIVE_INFINITY" : "Double.POSITIVE_INFINITY") }
                return .text(QueryCodeText.doubleLiteral(double))
            case .string(let string): return .text(JavaQueryCode.string(string))
            case .document(let document): return self.document(document)
            case .array(let elements): return list(elements)
            case .binary(let binary):
                if let uuid = QueryCodeText.uuidText(binary) {
                    imports.formUnion(["org.bson.BsonBinary", "java.util.UUID"])
                    return .text("new BsonBinary(UUID.fromString(\"\(uuid)\"))")
                }
                imports.formUnion(["org.bson.types.Binary", "java.util.Base64"])
                return .text("new Binary(" + subtype(binary.subtype) + ", Base64.getDecoder().decode(\"\(QueryCodeText.base64(binary))\"))")
            case .undefined:
                imports.insert("org.bson.BsonUndefined")
                return .text("new BsonUndefined()")
            case .objectId(let id):
                imports.insert("org.bson.types.ObjectId")
                return .text("new ObjectId(\"\(id.hex)\")")
            case .bool(let bool): return .text(String(bool))
            case .date(let date):
                imports.insert("java.time.Instant")
                if let iso = date.iso8601String { return .text("Instant.parse(\"\(iso)\")") }
                return .text("Instant.ofEpochMilli(\(date.millisecondsSinceEpoch)L)")
            case .null: return .text("null")
            case .regex(let regex):
                imports.insert("org.bson.BsonRegularExpression")
                let options = regex.options.isEmpty ? "" : ", " + JavaQueryCode.string(regex.options)
                return .text("new BsonRegularExpression(" + JavaQueryCode.string(regex.pattern) + options + ")")
            case .dbPointer(let namespace, let id):
                imports.formUnion(["org.bson.BsonDbPointer", "org.bson.types.ObjectId"])
                return .text("new BsonDbPointer(" + JavaQueryCode.string(namespace) + ", new ObjectId(\"\(id.hex)\"))")
            case .javascript(let code):
                imports.insert("org.bson.types.Code")
                return .text("new Code(" + JavaQueryCode.string(code) + ")")
            case .symbol(let symbol):
                imports.insert("org.bson.types.Symbol")
                return .text("new Symbol(" + JavaQueryCode.string(symbol) + ")")
            case .javascriptWithScope(let code, let scope):
                imports.insert("org.bson.types.CodeWithScope")
                return "new CodeWithScope(" + JavaQueryCode.string(code) + ", " + document(scope) + ")"
            case .int32(let int): return .text(String(int))
            case .timestamp(let timestamp):
                imports.insert("org.bson.BsonTimestamp")
                if Int32(exactly: timestamp.seconds) != nil, Int32(exactly: timestamp.increment) != nil {
                    return .text("new BsonTimestamp(\(timestamp.seconds), \(timestamp.increment))")
                }
                // Past 2³¹ seconds the (int, int) constructor can't take them: the 64-bit value, seconds in the high half.
                return .text("new BsonTimestamp(0x" + QueryCodeText.hexDigits(timestamp.rawValue, width: 16, uppercase: true) + "L)")
            case .int64(let int): return .text("\(int)L")
            case .decimal128(let decimal):
                imports.insert("org.bson.types.Decimal128")
                return .text("Decimal128.parse(\"\(decimal)\")")
            case .minKey:
                imports.insert("org.bson.types.MinKey")
                return .text("new MinKey()")
            case .maxKey:
                imports.insert("org.bson.types.MaxKey")
                return .text("new MaxKey()")
            }
        }

        private mutating func subtype(_ subtype: UInt8) -> String {
            let names: [UInt8: String] = [
                0x00: "BINARY", 0x01: "FUNCTION", 0x02: "OLD_BINARY", 0x03: "UUID_LEGACY", 0x04: "UUID_STANDARD", 0x05: "MD5",
                0x06: "ENCRYPTED", 0x07: "COLUMN", 0x08: "SENSITIVE", 0x09: "VECTOR", 0x80: "USER_DEFINED",
            ]
            guard let name = names[subtype] else { return "(byte) 0x" + QueryCodeText.hexDigits(Int(subtype), width: 2, uppercase: true) }
            imports.insert("org.bson.BsonBinarySubType")
            return "BsonBinarySubType." + name
        }

        /// `new Document("a", 1).append("b", 2)`, one `append` per line when it doesn't fit.
        mutating func document(_ document: BSONDocument) -> CodeLayout {
            guard let first = document.first else { return .text("new Document()") }
            if QueryCodeText.hasRepeatedNames(document) {
                notes.add("A document repeats a field name; a Document keeps only the last value.")
            }
            let head = "new Document(" + JavaQueryCode.string(first.key) + ", " + value(first.value) + ")"
            var appends: [CodeLayout] = []
            for element in document.dropFirst() {
                appends.append(".append(" + JavaQueryCode.string(element.key) + ", " + value(element.value) + ")")
            }
            return JavaQueryCode.chain(head, appends)
        }

        /// `Arrays.asList(…)`, which (unlike `List.of`) holds nulls.
        mutating func list(_ elements: [BSONValue]) -> CodeLayout {
            imports.insert("java.util.Arrays")
            // A lone null would be taken as the whole array of arguments.
            if elements == [.null] { return .text("Arrays.asList((Object) null)") }
            var items: [CodeLayout] = []
            for element in elements { items.append(value(element)) }
            guard !items.isEmpty else { return .text("Arrays.asList()") }
            return .group(.concat([.text("Arrays.asList("), .nest(continuation, .concat([.softLine, .separated(items)])), .text(")")]))
        }
    }

    /// `head.call().call()` on one line when it fits, otherwise one call per continuation line.
    static func chain(_ head: CodeLayout, _ calls: [CodeLayout]) -> CodeLayout {
        guard !calls.isEmpty else { return head }
        return .group(head + .nest(continuation, .concat(calls.flatMap { [CodeLayout.softLine, $0] })))
    }

    /// A double-quoted string. Only characters with a named escape, and control or invisible
    /// characters as `\uXXXX`, are escaped; line breaks and quotes always use their named escapes,
    /// because Java reads `\u000a` as an actual line break before it reads the string.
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
