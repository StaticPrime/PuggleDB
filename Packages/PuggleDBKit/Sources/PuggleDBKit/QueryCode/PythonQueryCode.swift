/// A Python program on PyMongo: `with MongoClient(…) as client:`, the find's options as keyword
/// arguments (a find's sort or hint as a list of `(field, direction)` pairs, as PyMongo documents
/// them; an aggregation's hint as a dict, since `aggregate` passes it on unchanged), and
/// a `for` loop that prints each document. It's laid out in the style Python's code formatters use,
/// so formatting it changes nothing.
///
/// Values keep their exact BSON types: a Python `int` is sent as an Int32 when it fits, so an
/// Int64 is `Int64(…)`; a float is a Double; dates are UTC `datetime`s (`DatetimeMS` outside the
/// years `datetime` can hold). PyMongo can't send BSON undefined, symbols or DBPointers; those are
/// written as the closest type, with a comment saying so.
enum PythonQueryCode {
    static let renderer = CodeRenderer(width: 88, indentUnit: "    ")

    static func program(_ query: QueryCodeQuery, connectionString: String) -> String {
        var writer = Writer()
        let statement = writer.cursorStatement(query)

        var program = CodeProgram(renderer: renderer)
        let standardLibrary = writer.imports.filter { !$0.module.hasPrefix("bson") }
        let thirdParty = writer.imports.filter { $0.module.hasPrefix("bson") } + [Import(module: "pymongo", name: "MongoClient")]
        for group in [standardLibrary, thirdParty] where !group.isEmpty {
            for line in importLines(group) { program.line(line) }
            program.line()
        }
        program.line("with MongoClient(" + string(connectionString) + ") as client:")
        program.line("collection = client[" + string(query.namespace.database) + "][" + string(query.namespace.collection) + "]", 1)
        program.comments(writer.notes.commentLines(), marker: "#", 1)
        program.statement(statement, 1)
        program.line("for document in cursor:", 1)
        program.line("print(document)", 2)
        return program.text
    }

    struct Import: Hashable {
        var module: String
        var name: String
    }

    /// `from module import a, b`, one statement per module: the standard library, then third-party
    /// modules, each sorted, names sorted without regard to case. A line too long is parenthesized
    /// with one name per line.
    private static func importLines(_ imports: [Import]) -> [String] {
        let byModule = Dictionary(grouping: imports, by: \.module)
        return byModule.keys.sorted().flatMap { module -> [String] in
            let names = Set(byModule[module, default: []].map(\.name)).sorted { $0.lowercased() < $1.lowercased() }
            let line = "from \(module) import " + names.joined(separator: ", ")
            guard line.count > renderer.width else { return [line] }
            return ["from \(module) import ("] + names.map { "    \($0)," } + [")"]
        }
    }

    struct Writer {
        var imports: [Import] = []
        var notes = QueryCodeNotes()

        private mutating func use(_ module: String, _ name: String) {
            let item = Import(module: module, name: name)
            if !imports.contains(item) { imports.append(item) }
        }

        /// `cursor = collection.find(filter, projection, sort=…, …)` or `….aggregate(pipeline, …)`.
        mutating func cursorStatement(_ query: QueryCodeQuery) -> CodeLayout {
            var arguments: [CodeLayout] = []
            let method: String
            switch query.operation {
            case .find(let find):
                method = "find"
                arguments.append(document(find.filter))
                if let projection = find.projection { arguments.append(document(projection)) }
                if let sort = find.sort { arguments.append("sort=" + pairs(sort)) }
                if let skip = find.skip { arguments.append(.text("skip=\(skip)")) }
                if let limit = find.limit { arguments.append(.text("limit=\(limit)")) }
                if let hint = query.hint { arguments.append("hint=" + self.hint(hint)) }
                if let collation = query.collation { arguments.append("collation=" + document(collation)) }
                if let allowDiskUse = query.allowDiskUse { arguments.append(.text("allow_disk_use=" + (allowDiskUse ? "True" : "False"))) }
                if let maxTimeMS = query.maxTimeMS { arguments.append(.text("max_time_ms=\(maxTimeMS)")) }
            case .aggregate(let pipeline):
                method = "aggregate"
                arguments.append(list(pipeline.map(BSONValue.document)))
                if let allowDiskUse = query.allowDiskUse { arguments.append(.text("allowDiskUse=" + (allowDiskUse ? "True" : "False"))) }
                if let collation = query.collation { arguments.append("collation=" + document(collation)) }
                // aggregate passes its hint on as it is, so a key pattern is a dict here.
                if let hint = query.hint { arguments.append("hint=" + value(hint.bsonValue)) }
                if let maxTimeMS = query.maxTimeMS { arguments.append(.text("maxTimeMS=\(maxTimeMS)")) }
            }
            if let comment = query.comment { arguments.append(.text("comment=" + PythonQueryCode.string(comment))) }
            return "cursor = collection." + method + "(" + PythonQueryCode.arguments(arguments) + ")"
        }

        /// A find's hint: an index by name, or a key pattern as `(field, direction)` pairs.
        private mutating func hint(_ hint: QueryHint) -> CodeLayout {
            switch hint {
            case .indexName(let name): .text(PythonQueryCode.string(name))
            case .keyPattern(let pattern): pairs(pattern)
            }
        }

        /// A sort or index key pattern as a list of `(field, direction)` pairs, the form PyMongo
        /// takes them in. PyMongo refuses a direction that isn't an integer, a string or a
        /// document, so a whole-number Double or Decimal128 (the same direction to the server)
        /// is written as an integer.
        private mutating func pairs(_ document: BSONDocument) -> CodeLayout {
            var items: [CodeLayout] = []
            for element in document {
                var direction = element.value
                switch element.value {
                case .double(let double) where QueryCodeText.isWholeNumber(double):
                    direction = .integer(Int(double))
                case .decimal128(let decimal):
                    if let number = Double(decimal.description), QueryCodeText.isWholeNumber(number), let integer = Int(exactly: number) {
                        direction = .integer(integer)
                    }
                default: break
                }
                if direction != element.value {
                    notes.add("PyMongo takes sort and index directions only as integers, strings or documents, "
                        + "so a Double or Decimal128 direction is written as the same integer.")
                }
                items.append(.bracketed("(", [.text(PythonQueryCode.string(element.key)), value(direction)], ")", trailingComma: true))
            }
            return .bracketed("[", items, "]", trailingComma: true)
        }

        mutating func value(_ value: BSONValue) -> CodeLayout {
            let call = PythonQueryCode.call
            let string = PythonQueryCode.string
            switch value {
            case .double(let double):
                if double.isNaN { return .text("float(\"nan\")") }
                if double.isInfinite { return .text(double < 0 ? "float(\"-inf\")" : "float(\"inf\")") }
                return .text(QueryCodeText.doubleLiteral(double))
            case .string(let text): return .text(string(text))
            case .document(let document): return self.document(document)
            case .array(let elements): return list(elements)
            case .binary(let binary):
                use("bson", "Binary")
                if let uuid = QueryCodeText.uuidText(binary) {
                    use("uuid", "UUID")
                    return call("Binary.from_uuid", [call("UUID", [.text("\"\(uuid)\"")])])
                }
                use("base64", "b64decode")
                return call("Binary", [call("b64decode", [.text("\"\(QueryCodeText.base64(binary))\"")]), .text(String(binary.subtype))])
            case .undefined:
                notes.add("PyMongo can't send BSON undefined, so it's written as None.")
                return .text("None")
            case .objectId(let id):
                use("bson", "ObjectId")
                return call("ObjectId", [.text("\"\(id.hex)\"")])
            case .bool(let bool): return .text(bool ? "True" : "False")
            case .date(let date): return self.date(date)
            case .null: return .text("None")
            case .regex(let regex):
                use("bson", "Regex")
                let options: [CodeLayout] = regex.options.isEmpty ? [] : [.text(string(regex.options))]
                return call("Regex", [.text(string(regex.pattern))] + options)
            case .dbPointer(let namespace, let id):
                notes.add("PyMongo can't send a BSON DBPointer, so it's written as a DBRef.")
                use("bson", "DBRef")
                return call("DBRef", [.text(string(namespace)), self.value(.objectId(id))])
            case .javascript(let code):
                use("bson", "Code")
                return call("Code", [.text(string(code))])
            case .symbol(let symbol):
                notes.add("PyMongo can't send a BSON symbol, so it's written as a string.")
                return .text(string(symbol))
            case .javascriptWithScope(let code, let scope):
                use("bson", "Code")
                return call("Code", [.text(string(code)), document(scope)])
            case .int32(let int): return .text(String(int))
            case .timestamp(let timestamp):
                use("bson", "Timestamp")
                return call("Timestamp", [.text(String(timestamp.seconds)), .text(String(timestamp.increment))])
            case .int64(let int):
                use("bson", "Int64")
                return call("Int64", [.text(String(int))])
            case .decimal128(let decimal):
                use("bson", "Decimal128")
                return call("Decimal128", [.text("\"\(decimal)\"")])
            case .minKey:
                use("bson", "MinKey")
                return .text("MinKey()")
            case .maxKey:
                use("bson", "MaxKey")
                return .text("MaxKey()")
            }
        }

        /// A UTC `datetime` to the microsecond; `DatetimeMS` (exact milliseconds) for years
        /// `datetime` can't hold.
        private mutating func date(_ date: BSONDate) -> CodeLayout {
            guard let parts = QueryCodeText.dateParts(date), parts.year >= 1 else {
                use("bson", "DatetimeMS")
                return PythonQueryCode.call("DatetimeMS", [.text(String(date.millisecondsSinceEpoch))])
            }
            use("datetime", "datetime")
            use("datetime", "timezone")
            var fields = [parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second].map(String.init)
            if parts.millisecond > 0 { fields.append(String(parts.millisecond * 1000)) }
            fields.append("tzinfo=timezone.utc")
            return PythonQueryCode.call("datetime", fields.map(CodeLayout.text))
        }

        mutating func document(_ document: BSONDocument) -> CodeLayout {
            if QueryCodeText.hasRepeatedNames(document) {
                notes.add("A document repeats a field name; a Python dict keeps only the last value.")
            }
            var items: [CodeLayout] = []
            for element in document {
                items.append(PythonQueryCode.string(element.key) + ": " + value(element.value))
            }
            return .bracketed("{", items, "}", trailingComma: true)
        }

        mutating func list(_ elements: [BSONValue]) -> CodeLayout {
            var items: [CodeLayout] = []
            for element in elements { items.append(value(element)) }
            return .bracketed("[", items, "]", trailingComma: true)
        }
    }

    /// A call split the way Python's formatters split one: on one line when it fits, then the
    /// arguments together on a line of their own, then one argument per line with a trailing comma.
    static func call(_ name: String, _ arguments: [CodeLayout]) -> CodeLayout {
        guard !arguments.isEmpty else { return .text(name + "()") }
        return .group(.concat([
            .text(name + "("),
            .nest(1, .concat([.softLine, .group(.separated(arguments, trailing: true))])),
            .softLine,
            .text(")"),
        ]))
    }

    /// The query's arguments: on one line when they fit; otherwise a lone argument on a line of
    /// its own, or one argument per line with a trailing comma.
    static func arguments(_ arguments: [CodeLayout]) -> CodeLayout {
        .group(.concat([.nest(1, .concat([.softLine, .separated(arguments, trailing: arguments.count > 1)])), .softLine]))
    }

    /// A string literal in the formatters' style: double quotes, or single quotes when that needs fewer
    /// escapes; a raw string (`r"…"`) when it has backslashes and nothing else to escape, as
    /// regular expressions often do.
    static func string(_ text: String) -> String {
        let scalars = text.unicodeScalars
        let doubleQuotes = scalars.filter { $0 == "\"" }.count
        let singleQuotes = scalars.filter { $0 == "'" }.count
        let quote: Unicode.Scalar = doubleQuotes > singleQuotes ? "'" : "\""
        if scalars.contains("\\"), !scalars.contains(quote), scalars.last != "\\",
           !scalars.contains(where: QueryCodeText.needsEscape) {
            return "r" + String(quote) + text + String(quote)
        }
        var result = String(quote)
        for scalar in scalars {
            switch scalar {
            case quote: result += "\\" + String(quote)
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if QueryCodeText.needsEscape(scalar) {
                    result += scalar.value <= 0xFF
                        ? "\\x" + QueryCodeText.hexDigits(scalar.value, width: 2)
                        : "\\u" + QueryCodeText.hexDigits(scalar.value, width: 4)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + String(quote)
    }
}
