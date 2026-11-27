/// A Go program on the v2 driver (`go.mongodb.org/mongo-driver/v2`), laid out in Go's standard format:
/// documents as ordered `bson.D` (with keyed `bson.E` fields, which Go's own checks ask for),
/// arrays as `bson.A`, a pipeline as `mongo.Pipeline`, the options
/// from `options.Find()` or `options.Aggregate()`, every error checked, and each result printed as
/// Extended JSON.
///
/// Values keep their exact BSON types: `int32(5)`, `int64(5)`, `5.0` (a float64), and the bson
/// package's types for the rest, deprecated ones included. Values the bson package only parses
/// with an error (ObjectIDs, Decimal128s, UUIDs, base64 data) go through small `must…` helpers at
/// the end of the program. The v2 driver has no maxTimeMS option, and deliberately sends none with
/// a query that returns a cursor, so a time limit is a context timeout.
enum GoQueryCode {
    static let renderer = CodeRenderer(width: 100, indentUnit: "\t")

    enum Helper: CaseIterable {
        case objectID, decimal128, uuid, base64
    }

    static func program(_ query: QueryCodeQuery, connectionString: String) -> String {
        var writer = Writer()
        var statements: [CodeLayout] = []
        let call: String
        switch query.operation {
        case .find(let find):
            statements.append("filter := " + writer.document(find.filter))
            var setters: [CodeLayout] = []
            if let projection = find.projection { setters.append("SetProjection(" + writer.document(projection) + ")") }
            if let sort = find.sort { setters.append("SetSort(" + writer.document(sort) + ")") }
            if let skip = find.skip { setters.append(.text("SetSkip(\(skip))")) }
            if let limit = find.limit { setters.append(.text("SetLimit(\(limit))")) }
            if let hint = query.hint { setters.append("SetHint(" + writer.value(hint.bsonValue) + ")") }
            if let collation = query.collation { setters.append(.text("SetCollation(" + writer.collation(collation) + ")")) }
            if let allowDiskUse = query.allowDiskUse { setters.append(.text("SetAllowDiskUse(\(allowDiskUse))")) }
            if let comment = query.comment { setters.append(.text("SetComment(" + string(comment) + ")")) }
            if setters.isEmpty {
                call = "collection.Find(ctx, filter)"
            } else {
                statements.append(chain("opts := options.Find()", setters))
                call = "collection.Find(ctx, filter, opts)"
            }
        case .aggregate(let pipeline):
            var stages: [CodeLayout] = []
            for stage in pipeline { stages.append(writer.document(stage, elided: true)) }
            statements.append("pipeline := " + composite("mongo.Pipeline", stages))
            var setters: [CodeLayout] = []
            if let allowDiskUse = query.allowDiskUse { setters.append(.text("SetAllowDiskUse(\(allowDiskUse))")) }
            if let collation = query.collation { setters.append(.text("SetCollation(" + writer.collation(collation) + ")")) }
            if let hint = query.hint { setters.append("SetHint(" + writer.value(hint.bsonValue) + ")") }
            if let comment = query.comment { setters.append(.text("SetComment(" + string(comment) + ")")) }
            if setters.isEmpty {
                call = "collection.Aggregate(ctx, pipeline)"
            } else {
                statements.append(chain("opts := options.Aggregate()", setters))
                call = "collection.Aggregate(ctx, pipeline, opts)"
            }
        }

        var standard: Set<String> = writer.standardImports.union(["context", "fmt", "log"])
        if query.maxTimeMS != nil { standard.insert("time") }
        if writer.helpers.contains(.base64) { standard.insert("encoding/base64") }
        if writer.helpers.contains(.uuid) { standard.formUnion(["encoding/hex", "strings"]) }

        var program = CodeProgram(renderer: renderer)
        program.line("package main")
        program.line()
        program.line("import (")
        for name in standard.sorted() { program.line("\"\(name)\"", 1) }
        program.line()
        program.line("\"go.mongodb.org/mongo-driver/v2/bson\"", 1)
        program.line("\"go.mongodb.org/mongo-driver/v2/mongo\"", 1)
        program.line("\"go.mongodb.org/mongo-driver/v2/mongo/options\"", 1)
        program.line(")")
        program.line()
        program.line("func main() {")
        program.line("client, err := mongo.Connect(options.Client().ApplyURI(" + string(connectionString) + "))", 1)
        fatalUnless("err != nil", program: &program, level: 1)
        program.line("defer func() {", 1)
        program.line("if err := client.Disconnect(context.Background()); err != nil {", 2)
        program.line("log.Fatal(err)", 3)
        program.line("}", 2)
        program.line("}()", 1)
        program.line()
        program.line("collection := client.Database(" + string(query.namespace.database) + ").Collection("
            + string(query.namespace.collection) + ")", 1)
        program.comments(writer.notes.commentLines(), marker: "//", 1)
        for statement in statements { program.statement(statement, 1) }
        if let maxTimeMS = query.maxTimeMS {
            program.line("// The query's time limit. The v2 driver doesn't send maxTimeMS with a query that", 1)
            program.line("// returns a cursor; this context's deadline stops it instead.", 1)
            program.line("ctx, cancel := context.WithTimeout(context.Background(), \(maxTimeMS)*time.Millisecond)", 1)
            program.line("defer cancel()", 1)
        } else {
            program.line("ctx := context.Background()", 1)
        }
        program.line("cursor, err := " + call, 1)
        fatalUnless("err != nil", program: &program, level: 1)
        program.line("defer cursor.Close(ctx)", 1)
        program.line("for cursor.Next(ctx) {", 1)
        program.line("text, err := bson.MarshalExtJSON(cursor.Current, false, false)", 2)
        fatalUnless("err != nil", program: &program, level: 2)
        program.line("fmt.Println(string(text))", 2)
        program.line("}", 1)
        program.line("if err := cursor.Err(); err != nil {", 1)
        program.line("log.Fatal(err)", 2)
        program.line("}", 1)
        program.line("}")
        for helper in Helper.allCases where writer.helpers.contains(helper) {
            program.line()
            for line in helperLines(helper) { program.line(line.text, line.level) }
        }
        return program.text
    }

    private static func fatalUnless(_ condition: String, program: inout CodeProgram, level: Int) {
        program.line("if \(condition) {", level)
        program.line("log.Fatal(err)", level + 1)
        program.line("}", level)
    }

    private static func helperLines(_ helper: Helper) -> [(text: String, level: Int)] {
        switch helper {
        case .objectID:
            [
                ("// mustObjectID returns the ObjectID these 24 hex digits spell, and stops the program if they don't.", 0),
                ("func mustObjectID(text string) bson.ObjectID {", 0),
                ("id, err := bson.ObjectIDFromHex(text)", 1),
                ("if err != nil {", 1), ("log.Fatal(err)", 2), ("}", 1),
                ("return id", 1),
                ("}", 0),
            ]
        case .decimal128:
            [
                ("// mustDecimal128 returns the Decimal128 these digits spell, and stops the program if they don't.", 0),
                ("func mustDecimal128(text string) bson.Decimal128 {", 0),
                ("value, err := bson.ParseDecimal128(text)", 1),
                ("if err != nil {", 1), ("log.Fatal(err)", 2), ("}", 1),
                ("return value", 1),
                ("}", 0),
            ]
        case .uuid:
            [
                ("// mustUUID returns a UUID as BSON binary subtype 4, and stops the program if the text isn't one.", 0),
                ("func mustUUID(text string) bson.Binary {", 0),
                ("data, err := hex.DecodeString(strings.ReplaceAll(text, \"-\", \"\"))", 1),
                ("if err != nil || len(data) != 16 {", 1), ("log.Fatalf(\"invalid UUID %q\", text)", 2), ("}", 1),
                ("return bson.Binary{Subtype: bson.TypeBinaryUUID, Data: data}", 1),
                ("}", 0),
            ]
        case .base64:
            [
                ("// mustBase64 returns the bytes this base64 text encodes, and stops the program if it isn't base64.", 0),
                ("func mustBase64(text string) []byte {", 0),
                ("data, err := base64.StdEncoding.DecodeString(text)", 1),
                ("if err != nil {", 1), ("log.Fatal(err)", 2), ("}", 1),
                ("return data", 1),
                ("}", 0),
            ]
        }
    }

    struct Writer {
        var standardImports: Set<String> = []
        var helpers: Set<Helper> = []
        var notes = QueryCodeNotes()

        /// `&options.Collation{…}` with the collation's options.
        mutating func collation(_ document: BSONDocument) -> String {
            let options = CollationOptions(document)
            if let note = options.note(driver: "The Go driver") { notes.add(note) }
            var fields: [String] = []
            if let locale = options.locale { fields.append("Locale: " + GoQueryCode.string(locale)) }
            if let caseLevel = options.caseLevel { fields.append("CaseLevel: \(caseLevel)") }
            if let caseFirst = options.caseFirst { fields.append("CaseFirst: " + GoQueryCode.string(caseFirst)) }
            if let strength = options.strength { fields.append("Strength: \(strength)") }
            if let numericOrdering = options.numericOrdering { fields.append("NumericOrdering: \(numericOrdering)") }
            if let alternate = options.alternate { fields.append("Alternate: " + GoQueryCode.string(alternate)) }
            if let maxVariable = options.maxVariable { fields.append("MaxVariable: " + GoQueryCode.string(maxVariable)) }
            if let normalization = options.normalization { fields.append("Normalization: \(normalization)") }
            if let backwards = options.backwards { fields.append("Backwards: \(backwards)") }
            return "&options.Collation{" + fields.joined(separator: ", ") + "}"
        }

        mutating func value(_ value: BSONValue) -> CodeLayout {
            switch value {
            case .double(let double):
                if double.isNaN || double.isInfinite || (double == 0 && double.sign == .minus) { standardImports.insert("math") }
                if double.isNaN { return .text("math.NaN()") }
                if double.isInfinite { return .text(double < 0 ? "math.Inf(-1)" : "math.Inf(1)") }
                // Go constants have no negative zero.
                if double == 0, double.sign == .minus { return .text("math.Copysign(0, -1)") }
                return .text(QueryCodeText.doubleLiteral(double))
            case .string(let string): return .text(GoQueryCode.string(string))
            case .document(let document): return self.document(document)
            case .array(let elements):
                var items: [CodeLayout] = []
                for element in elements { items.append(self.value(element)) }
                return GoQueryCode.composite("bson.A", items, hugging: elements.count == 1 && Self.isContainer(elements[0]))
            case .binary(let binary):
                if let uuid = QueryCodeText.uuidText(binary) {
                    helpers.insert(.uuid)
                    return .text("mustUUID(\"\(uuid)\")")
                }
                helpers.insert(.base64)
                return .text("bson.Binary{Subtype: \(subtype(binary.subtype)), Data: mustBase64(\"\(QueryCodeText.base64(binary))\")}")
            case .undefined: return .text("bson.Undefined{}")
            case .objectId(let id):
                helpers.insert(.objectID)
                return .text("mustObjectID(\"\(id.hex)\")")
            case .bool(let bool): return .text(String(bool))
            case .date(let date):
                guard let parts = QueryCodeText.dateParts(date) else { return .text("bson.DateTime(\(date.millisecondsSinceEpoch))") }
                standardImports.insert("time")
                return .text("time.Date(\(parts.year), time.\(Self.monthNames[parts.month - 1]), \(parts.day), \(parts.hour), "
                    + "\(parts.minute), \(parts.second), \(parts.millisecond * 1_000_000), time.UTC)")
            case .null: return .text("nil")
            case .regex(let regex):
                let options = regex.options.isEmpty ? "" : ", Options: " + GoQueryCode.string(regex.options)
                return .text("bson.Regex{Pattern: " + GoQueryCode.string(regex.pattern) + options + "}")
            case .dbPointer(let namespace, let id):
                helpers.insert(.objectID)
                return .text("bson.DBPointer{DB: " + GoQueryCode.string(namespace) + ", Pointer: mustObjectID(\"\(id.hex)\")}")
            case .javascript(let code): return .text("bson.JavaScript(" + GoQueryCode.string(code) + ")")
            case .symbol(let symbol): return .text("bson.Symbol(" + GoQueryCode.string(symbol) + ")")
            case .javascriptWithScope(let code, let scope):
                return "bson.CodeWithScope{Code: " + GoQueryCode.string(code) + ", Scope: " + document(scope) + "}"
            case .int32(let int): return .text("int32(\(int))")
            case .timestamp(let timestamp): return .text("bson.Timestamp{T: \(timestamp.seconds), I: \(timestamp.increment)}")
            case .int64(let int): return .text("int64(\(int))")
            case .decimal128(let decimal):
                helpers.insert(.decimal128)
                return .text("mustDecimal128(\"\(decimal)\")")
            case .minKey: return .text("bson.MinKey{}")
            case .maxKey: return .text("bson.MaxKey{}")
            }
        }

        private static let monthNames = [
            "January", "February", "March", "April", "May", "June",
            "July", "August", "September", "October", "November", "December",
        ]

        private static func isContainer(_ value: BSONValue) -> Bool {
            switch value {
            case .document(let document): !document.isEmpty
            case .array(let elements): !elements.isEmpty
            default: false
            }
        }

        private func subtype(_ subtype: UInt8) -> String {
            let names: [UInt8: String] = [
                0x00: "TypeBinaryGeneric", 0x01: "TypeBinaryFunction", 0x02: "TypeBinaryBinaryOld", 0x03: "TypeBinaryUUIDOld",
                0x04: "TypeBinaryUUID", 0x05: "TypeBinaryMD5", 0x06: "TypeBinaryEncrypted", 0x07: "TypeBinaryColumn",
                0x08: "TypeBinarySensitive", 0x09: "TypeBinaryVector", 0x80: "TypeBinaryUserDefined",
            ]
            return names[subtype].map { "bson." + $0 } ?? "0x" + QueryCodeText.hexDigits(subtype, width: 2)
        }

        /// `bson.D{{Key: "a", Value: int32(1)}, …}`, with keyed fields, which Go's own checks ask for.
        /// In a `mongo.Pipeline` (`elided`) the type is left out, as Go's simplified format writes it.
        /// A single field whose value is a document or array stays on the opening line, so only the
        /// value breaks: `bson.D{{Key: "$match", Value: bson.D{` … `}}}`.
        mutating func document(_ document: BSONDocument, elided: Bool = false) -> CodeLayout {
            var items: [CodeLayout] = []
            for element in document {
                items.append("{Key: " + GoQueryCode.string(element.key) + ", Value: " + value(element.value) + "}")
            }
            let hugging = document.count == 1 && Self.isContainer(document[0].value)
            return GoQueryCode.composite(elided ? "" : "bson.D", items, hugging: hugging)
        }
    }

    /// `type{a, b}` on one line, or one element per line with trailing commas, as Go's format requires.
    /// A hugging literal keeps its one element on the opening line: `type{element}`.
    static func composite(_ type: String, _ items: [CodeLayout], hugging: Bool = false) -> CodeLayout {
        guard !items.isEmpty else { return .text(type + "{}") }
        if hugging, items.count == 1 { return type + "{" + items[0] + "}" }
        return .group(.concat([
            .text(type + "{"),
            .nest(1, .concat([.softLine, .separated(items, trailing: true)])),
            .softLine,
            .text("}"),
        ]))
    }

    /// `head.SetA(…).SetB(…)` on one line when it fits, otherwise one setter per line, each line
    /// but the last ending in `.` so Go reads them as one expression.
    static func chain(_ head: String, _ setters: [CodeLayout]) -> CodeLayout {
        .group(.concat([.text(head), .nest(1, .concat(setters.flatMap { [CodeLayout.text("."), .softLine, $0] }))]))
    }

    /// An interpreted string literal; a raw one (`` `…` ``) when it has backslashes and nothing else
    /// to escape, as regular expressions often do.
    static func string(_ text: String) -> String {
        let scalars = text.unicodeScalars
        if scalars.contains("\\"), !scalars.contains("`"), !scalars.contains(where: QueryCodeText.needsEscape) {
            return "`" + text + "`"
        }
        var result = "\""
        for scalar in scalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if QueryCodeText.needsEscape(scalar) {
                    result += "\\u" + QueryCodeText.hexDigits(scalar.value, width: 4)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }
}
