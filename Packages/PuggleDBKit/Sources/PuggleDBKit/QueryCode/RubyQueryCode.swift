/// A Ruby program on the `mongo` gem: `Mongo::Client` with the database, documents as hashes with
/// string keys, the options as keyword arguments, and the client closed in `ensure`.
///
/// Values keep their exact BSON types: a Ruby Integer is sent as an Int32 when it fits, so an
/// Int64 is `BSON::Int64.new(…)`; a Float is a Double; the `bson` gem's classes cover the rest,
/// deprecated types included. A regular expression is `BSON::Regexp::Raw`, which keeps MongoDB's
/// pattern and flags as they are (a Ruby `Regexp` would change their meaning).
enum RubyQueryCode {
    static let renderer = CodeRenderer(width: 80, indentUnit: "  ")

    static func program(_ query: QueryCodeQuery, connectionString: String) -> String {
        var writer = Writer()
        let statement = writer.cursorStatement(query)

        var program = CodeProgram(renderer: renderer)
        program.line("require \"mongo\"")
        if writer.usesTime { program.line("require \"time\"") }
        program.line()
        program.line("client = Mongo::Client.new(" + string(connectionString) + ", database: " + string(query.namespace.database) + ")")
        program.line("begin")
        program.line("collection = client[" + string(query.namespace.collection) + "]", 1)
        program.comments(writer.notes.commentLines(), marker: "#", 1)
        program.statement(statement, 1)
        program.line("cursor.each do |document|", 1)
        program.line("puts document", 2)
        program.line("end", 1)
        program.line("ensure")
        program.line("client.close", 1)
        program.line("end")
        return program.text
    }

    struct Writer {
        var notes = QueryCodeNotes()
        /// Whether a date needs `Time.iso8601`, from the standard library's `time`.
        var usesTime = false

        /// `cursor = collection.find(filter, projection: …, …)` or `….aggregate(pipeline, …)`.
        mutating func cursorStatement(_ query: QueryCodeQuery) -> CodeLayout {
            var arguments: [CodeLayout]
            let method: String
            switch query.operation {
            case .find(let find):
                method = "find"
                arguments = [document(find.filter)]
                if let projection = find.projection { arguments.append("projection: " + document(projection)) }
                if let sort = find.sort { arguments.append("sort: " + document(sort)) }
                if let skip = find.skip { arguments.append(.text("skip: \(skip)")) }
                if let limit = find.limit { arguments.append(.text("limit: \(limit)")) }
                if let hint = query.hint { arguments.append("hint: " + value(hint.bsonValue)) }
                if let collation = query.collation { arguments.append("collation: " + document(collation)) }
                if let allowDiskUse = query.allowDiskUse { arguments.append(.text("allow_disk_use: \(allowDiskUse)")) }
            case .aggregate(let pipeline):
                method = "aggregate"
                arguments = [value(.array(pipeline.map(BSONValue.document)))]
                if let allowDiskUse = query.allowDiskUse { arguments.append(.text("allow_disk_use: \(allowDiskUse)")) }
                if let collation = query.collation { arguments.append("collation: " + document(collation)) }
                if let hint = query.hint { arguments.append("hint: " + value(hint.bsonValue)) }
            }
            if let maxTimeMS = query.maxTimeMS { arguments.append(.text("max_time_ms: \(maxTimeMS)")) }
            if let comment = query.comment { arguments.append(.text("comment: " + RubyQueryCode.string(comment))) }
            return "cursor = collection." + method + "(" + RubyQueryCode.arguments(arguments) + ")"
        }

        mutating func value(_ value: BSONValue) -> CodeLayout {
            switch value {
            case .double(let double):
                if double.isNaN { return .text("Float::NAN") }
                if double.isInfinite { return .text(double < 0 ? "-Float::INFINITY" : "Float::INFINITY") }
                return .text(QueryCodeText.doubleLiteral(double))
            case .string(let string): return .text(RubyQueryCode.string(string))
            case .document(let document): return self.document(document)
            case .array(let elements):
                var items: [CodeLayout] = []
                for element in elements { items.append(self.value(element)) }
                return .bracketed("[", items, "]")
            case .binary(let binary):
                if let uuid = QueryCodeText.uuidText(binary) { return .text("BSON::Binary.from_uuid(\"\(uuid)\")") }
                return .text("BSON::Binary.new(\"\(QueryCodeText.base64(binary))\".unpack1(\"m0\"), \(subtype(binary.subtype)))")
            case .undefined: return .text("BSON::Undefined.new")
            case .objectId(let id): return .text("BSON::ObjectId.from_string(\"\(id.hex)\")")
            case .bool(let bool): return .text(String(bool))
            case .date(let date):
                if let iso = date.iso8601String {
                    usesTime = true
                    return .text("Time.iso8601(\"\(iso)\")")
                }
                let (seconds, milliseconds) = Self.floorDivide(date.millisecondsSinceEpoch, 1000)
                return .text("Time.at(\(seconds), \(milliseconds), :millisecond).utc")
            case .null: return .text("nil")
            case .regex(let regex):
                let options = regex.options.isEmpty ? "" : ", " + RubyQueryCode.string(regex.options)
                return .text("BSON::Regexp::Raw.new(" + RubyQueryCode.string(regex.pattern) + options + ")")
            case .dbPointer(let namespace, let id):
                return .text("BSON::DbPointer.new(" + RubyQueryCode.string(namespace) + ", BSON::ObjectId.from_string(\"\(id.hex)\"))")
            case .javascript(let code): return .text("BSON::Code.new(" + RubyQueryCode.string(code) + ")")
            case .symbol(let symbol): return .text("BSON::Symbol::Raw.new(" + RubyQueryCode.string(symbol) + ")")
            case .javascriptWithScope(let code, let scope):
                return "BSON::CodeWithScope.new(" + RubyQueryCode.string(code) + ", " + document(scope) + ")"
            case .int32(let int): return .text(String(int))
            case .timestamp(let timestamp): return .text("BSON::Timestamp.new(\(timestamp.seconds), \(timestamp.increment))")
            case .int64(let int): return .text("BSON::Int64.new(\(int))")
            case .decimal128(let decimal): return .text("BSON::Decimal128.new(\"\(decimal)\")")
            case .minKey: return .text("BSON::MinKey.new")
            case .maxKey: return .text("BSON::MaxKey.new")
            }
        }

        private static func floorDivide(_ value: Int64, _ divisor: Int64) -> (Int64, Int64) {
            let remainder = value % divisor
            return remainder < 0 ? (value / divisor - 1, remainder + divisor) : (value / divisor, remainder)
        }

        /// The gem's name for a subtype, or the subtype's byte as a binary string.
        private func subtype(_ subtype: UInt8) -> String {
            let names: [UInt8: String] = [
                0x00: "generic", 0x01: "function", 0x02: "old", 0x03: "uuid_old", 0x04: "uuid", 0x05: "md5",
                0x06: "ciphertext", 0x07: "column", 0x08: "sensitive", 0x09: "vector", 0x80: "user",
            ]
            return names[subtype].map { ":" + $0 } ?? "\"\\x" + QueryCodeText.hexDigits(subtype, width: 2, uppercase: true) + "\".b"
        }

        mutating func document(_ document: BSONDocument) -> CodeLayout {
            if QueryCodeText.hasRepeatedNames(document) {
                notes.add("A document repeats a field name; a Ruby hash keeps only the last value.")
            }
            var items: [CodeLayout] = []
            for element in document {
                items.append(RubyQueryCode.string(element.key) + " => " + value(element.value))
            }
            return .bracketed("{", items, "}", padded: true)
        }
    }

    /// Call arguments: on one line when they fit, otherwise one per line.
    static func arguments(_ arguments: [CodeLayout]) -> CodeLayout {
        guard arguments.count > 1 else { return arguments.first ?? .empty }
        return .group(.concat([.nest(1, .concat([.softLine, .separated(arguments)])), .softLine]))
    }

    /// A double-quoted string, with `#` escaped where it would start interpolation; single-quoted
    /// when it has backslashes and nothing else to escape, as regular expressions often do.
    static func string(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        if scalars.contains("\\"), !scalars.contains(where: QueryCodeText.needsEscape) {
            return "'" + PHPQueryCode.singleQuotedBody(scalars) + "'"
        }
        var result = "\""
        for (index, scalar) in scalars.enumerated() {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "#":
                let next = index + 1 < scalars.count ? scalars[index + 1] : nil
                result += next == "{" || next == "$" || next == "@" ? "\\#" : "#"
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
}
