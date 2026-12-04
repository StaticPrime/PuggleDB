/// A C# program on `MongoDB.Driver` (3.x): top-level statements, `BsonDocument`s built with
/// collection initializers, the options in a `FindOptions<BsonDocument>` or `AggregateOptions`, and
/// the cursor awaited and printed with `ForEachAsync`.
///
/// Values keep their exact BSON types: `5` is an Int32, `5L` an Int64, `5.0` a Double, Decimal128
/// is parsed from its digits, and every deprecated type but DBPointer has its own class. Two
/// driver habits are worked around: a negative zero is `new BsonDouble(-0.0)` (the implicit
/// conversion turns it into 0.0), and a document that repeats a field name allows it explicitly.
enum CSharpQueryCode {
    static let renderer = CodeRenderer(width: 100, indentUnit: "    ")

    static func program(_ query: QueryCodeQuery, connectionString: String) -> String {
        var writer = Writer()
        var statements: [CodeLayout] = []
        let call: String
        switch query.operation {
        case .find(let find):
            statements.append("var filter = " + writer.document(find.filter) + ";")
            var options: [CodeLayout] = []
            if let projection = find.projection { options.append("Projection = " + writer.document(projection)) }
            if let sort = find.sort { options.append("Sort = " + writer.document(sort)) }
            if let skip = find.skip { options.append(.text("Skip = \(skip)")) }
            if let limit = find.limit { options.append(.text("Limit = \(limit)")) }
            options += writer.sharedOptions(query, find: true)
            if options.isEmpty {
                call = "collection.FindAsync(filter)"
            } else {
                statements.append("var options = " + initializer("new FindOptions<BsonDocument>", options) + ";")
                call = "collection.FindAsync(filter, options)"
            }
        case .aggregate(let pipeline):
            var stages: [CodeLayout] = []
            for stage in pipeline { stages.append(writer.document(stage)) }
            statements.append("var pipeline = " + initializer("new BsonDocument[]", stages, empty: "Array.Empty<BsonDocument>()") + ";")
            let options = writer.sharedOptions(query, find: false)
            if options.isEmpty {
                call = "collection.AggregateAsync<BsonDocument>(pipeline)"
            } else {
                statements.append("var options = " + initializer("new AggregateOptions", options) + ";")
                call = "collection.AggregateAsync<BsonDocument>(pipeline, options)"
            }
        }

        var program = CodeProgram(renderer: renderer)
        program.line("using System;")
        program.line("using MongoDB.Bson;")
        program.line("using MongoDB.Driver;")
        program.line()
        program.line("using var client = new MongoClient(" + string(connectionString) + ");")
        program.line("var collection = client.GetDatabase(" + string(query.namespace.database)
            + ").GetCollection<BsonDocument>(" + string(query.namespace.collection) + ");")
        program.line()
        program.comments(writer.notes.commentLines(), marker: "//")
        for statement in statements { program.statement(statement) }
        program.line("using var cursor = await " + call + ";")
        program.line("await cursor.ForEachAsync(document => Console.WriteLine(document));")
        return program.text
    }

    struct Writer {
        var notes = QueryCodeNotes()

        /// The options a find and an aggregation share, as initializer assignments.
        mutating func sharedOptions(_ query: QueryCodeQuery, find: Bool) -> [CodeLayout] {
            var options: [CodeLayout] = []
            if !find, let allowDiskUse = query.allowDiskUse { options.append(.text("AllowDiskUse = \(allowDiskUse)")) }
            if !find, let collation = query.collation { options.append("Collation = " + self.collation(collation)) }
            if let hint = query.hint {
                switch hint {
                case .indexName(let name): options.append(.text("Hint = " + CSharpQueryCode.string(name)))
                case .keyPattern(let pattern): options.append("Hint = " + document(pattern))
                }
            }
            if find, let collation = query.collation { options.append("Collation = " + self.collation(collation)) }
            if find, let allowDiskUse = query.allowDiskUse { options.append(.text("AllowDiskUse = \(allowDiskUse)")) }
            if let maxTimeMS = query.maxTimeMS { options.append(.text("MaxTime = TimeSpan.FromMilliseconds(\(maxTimeMS))")) }
            if let comment = query.comment { options.append(.text("Comment = " + CSharpQueryCode.string(comment))) }
            return options
        }

        private mutating func collation(_ document: BSONDocument) -> CodeLayout {
            "Collation.FromBsonDocument(" + self.document(document) + ")"
        }

        mutating func value(_ value: BSONValue) -> CodeLayout {
            switch value {
            case .double(let double):
                if double.isNaN { return .text("double.NaN") }
                if double.isInfinite { return .text(double < 0 ? "double.NegativeInfinity" : "double.PositiveInfinity") }
                // The implicit conversion to BsonValue would turn -0.0 into 0.0.
                if double == 0, double.sign == .minus { return .text("new BsonDouble(-0.0)") }
                return .text(QueryCodeText.doubleLiteral(double))
            case .string(let string): return .text(CSharpQueryCode.string(string))
            case .document(let document): return self.document(document)
            case .array(let elements): return array(elements)
            case .binary(let binary):
                if let uuid = QueryCodeText.uuidText(binary) {
                    return .text("new BsonBinaryData(Guid.Parse(\"\(uuid)\"), GuidRepresentation.Standard)")
                }
                if binary.subtype == BSONBinary.oldBinarySubtype {
                    notes.add("The C# driver writes binary subtype 2 (old binary) as subtype 0.")
                }
                var subtype = binary.subtype
                // BsonBinaryData throws for a UUID subtype (3, the old one, or 4) whose bytes aren't 16.
                if subtype == 0x03 || subtype == BSONBinary.uuidSubtype, binary.data.count != 16 {
                    notes.add("The C# driver refuses a UUID (binary subtype 3 or 4) that isn't 16 bytes long, so it's written as subtype 0.")
                    subtype = 0x00
                }
                return .text("new BsonBinaryData(Convert.FromBase64String(\"\(QueryCodeText.base64(binary))\"), \(self.subtype(subtype)))")
            case .undefined: return .text("BsonUndefined.Value")
            case .objectId(let id): return .text("ObjectId.Parse(\"\(id.hex)\")")
            case .bool(let bool): return .text(String(bool))
            case .date(let date):
                guard let parts = QueryCodeText.dateParts(date), parts.year >= 1 else {
                    return .text("new BsonDateTime(\(date.millisecondsSinceEpoch))")
                }
                var fields = [parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second].map(String.init)
                if parts.millisecond > 0 { fields.append(String(parts.millisecond)) }
                return .text("new DateTime(" + fields.joined(separator: ", ") + ", DateTimeKind.Utc)")
            case .null: return .text("BsonNull.Value")
            case .regex(let regex):
                let options = regex.options.isEmpty ? "" : ", " + CSharpQueryCode.string(regex.options)
                return .text("new BsonRegularExpression(" + CSharpQueryCode.string(regex.pattern) + options + ")")
            case .dbPointer(let namespace, let id):
                notes.add("The C# driver can't send a BSON DBPointer, so it's written as a DBRef document ({ $ref, $id }).")
                return document(["$ref": .string(namespace), "$id": .objectId(id)])
            case .javascript(let code): return .text("new BsonJavaScript(" + CSharpQueryCode.string(code) + ")")
            case .symbol(let symbol): return .text("BsonSymbol.Create(" + CSharpQueryCode.string(symbol) + ")")
            case .javascriptWithScope(let code, let scope):
                return "new BsonJavaScriptWithScope(" + CSharpQueryCode.string(code) + ", " + document(scope) + ")"
            case .int32(let int): return .text(String(int))
            case .timestamp(let timestamp):
                if Int32(exactly: timestamp.seconds) != nil, Int32(exactly: timestamp.increment) != nil {
                    return .text("new BsonTimestamp(\(timestamp.seconds), \(timestamp.increment))")
                }
                // Past 2³¹ seconds the (int, int) constructor can't take them: the 64-bit value, seconds in the high half.
                return .text("new BsonTimestamp(unchecked((long)0x" + QueryCodeText.hexDigits(timestamp.rawValue, width: 16, uppercase: true) + "UL))")
            case .int64(let int): return .text("\(int)L")
            case .decimal128(let decimal): return .text("Decimal128.Parse(\"\(decimal)\")")
            case .minKey: return .text("BsonMinKey.Value")
            case .maxKey: return .text("BsonMaxKey.Value")
            }
        }

        private func subtype(_ subtype: UInt8) -> String {
            // OldBinary is marked obsolete, so subtype 2 is written as a number like unnamed ones.
            let names: [UInt8: String] = [
                0x00: "Binary", 0x01: "Function", 0x03: "UuidLegacy", 0x04: "UuidStandard", 0x05: "MD5",
                0x06: "Encrypted", 0x07: "Column", 0x08: "Sensitive", 0x09: "Vector", 0x80: "UserDefined",
            ]
            return names[subtype].map { "BsonBinarySubType." + $0 }
                ?? "(BsonBinarySubType)0x" + QueryCodeText.hexDigits(subtype, width: 2, uppercase: true)
        }

        mutating func document(_ document: BSONDocument, closing trailer: CodeLayout? = nil) -> CodeLayout {
            let head = QueryCodeText.hasRepeatedNames(document) ? "new BsonDocument(allowDuplicateNames: true)" : "new BsonDocument"
            var items: [CodeLayout] = []
            for element in document { items.append(self.element(element.key, element.value)) }
            return initializer(head, items, empty: "new BsonDocument()", trailer: trailer)
        }

        mutating func array(_ elements: [BSONValue], closing trailer: CodeLayout? = nil) -> CodeLayout {
            var items: [CodeLayout] = []
            for element in elements { items.append(value(element)) }
            return initializer("new BsonArray", items, empty: "new BsonArray()", trailer: trailer)
        }

        /// `{ "name", value }`. When a document or array value breaks over lines, its braces are
        /// indented under the name and the element's own `}` closes on a line of its own.
        private mutating func element(_ name: String, _ value: BSONValue) -> CodeLayout {
            let start = "{ " + CSharpQueryCode.string(name) + ", "
            let trailer = CodeLayout.nest(-1, .spaceLine) + "}"
            var value = value
            if case .dbPointer(let namespace, let id) = value {
                notes.add("The C# driver can't send a BSON DBPointer, so it's written as a DBRef document ({ $ref, $id }).")
                value = .document(["$ref": .string(namespace), "$id": .objectId(id)])
            }
            switch value {
            case .document(let document) where !document.isEmpty:
                return start + .nest(1, self.document(document, closing: trailer))
            case .array(let elements) where !elements.isEmpty:
                return start + .nest(1, array(elements, closing: trailer))
            default:
                return start + self.value(value) + " }"
            }
        }
    }

    /// `head { item, item }` on one line, or broken with the braces on lines of their own and a
    /// trailing comma after each item. `trailer` follows the closing brace inside the same group.
    static func initializer(_ head: String, _ items: [CodeLayout], empty: String? = nil, trailer: CodeLayout? = nil) -> CodeLayout {
        guard !items.isEmpty else { return .text(empty ?? head + " { }") }
        var parts: [CodeLayout] = [
            .text(head), .spaceLine, .text("{"),
            .nest(1, .concat([.spaceLine, .separated(items, trailing: true)])),
            .spaceLine, .text("}"),
        ]
        if let trailer { parts.append(trailer) }
        return .group(.concat(parts))
    }

    /// A string literal: verbatim (`@"…"`) when it has backslashes and nothing else to escape, as
    /// regular expressions often do; otherwise a regular one with escapes.
    static func string(_ text: String) -> String {
        let scalars = text.unicodeScalars
        if scalars.contains("\\"), !scalars.contains(where: QueryCodeText.needsEscape) {
            return "@\"" + ScalarText.doubling("\"", in: text) + "\""
        }
        var result = "\""
        for scalar in scalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\0": result += "\\0"
            default:
                if QueryCodeText.needsEscape(scalar) {
                    result += QueryCodeText.utf16Escape(scalar, uppercase: true)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }
}
