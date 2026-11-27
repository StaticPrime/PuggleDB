/// The MongoDB shell's statement for a query, as it's typed there: `use <database>`, then
/// `db.getCollection("…").find(…)` with cursor methods for its options, or
/// `db.getCollection("…").aggregate([…], { … })`.
///
/// Values are written in the shell syntax the app shows (`ShellSyntax`), with three changes that
/// keep each type exact in the MongoDB shell too, where a bare number is a JavaScript number: a
/// whole-number Double is `Double(5)` (`5.0` would arrive as an Int32), an Int64 is always
/// `NumberLong("…")` (the shell warns about a bare number there), and a symbol is
/// `BSONSymbol("…")` (`Symbol` is JavaScript's own). The app's parser reads all three.
enum ShellQueryCode {
    static let renderer = CodeRenderer(width: 80, indentUnit: "  ")

    static func program(_ query: QueryCodeQuery) -> String {
        var program = CodeProgram(renderer: renderer)
        program.line("use " + query.namespace.database)
        program.statement(statement(query))
        return program.text
    }

    /// The statement without `use`.
    static func statement(_ query: QueryCodeQuery) -> CodeLayout {
        let collection = "db.getCollection(" + quoted(query.namespace.collection) + ")"
        switch query.operation {
        case .find(let find):
            var parts: [CodeLayout] = [.text(collection + ".find(")]
            if let projection = find.projection {
                parts.append(.group(.concat([
                    .nest(1, .concat([.softLine, document(find.filter), .text(","), .spaceLine, document(projection)])),
                    .softLine,
                ])))
            } else {
                parts.append(document(find.filter))
            }
            parts += [.text(")"), .fitsBoundary]
            if let sort = find.sort { parts.append(".sort(" + chained(document(sort)) + ")") }
            if let skip = find.skip { parts.append(.text(".skip(\(skip))")) }
            if let limit = find.limit { parts.append(.text(".limit(\(limit))")) }
            if let hint = query.hint { parts.append(".hint(" + chained(value(hint.bsonValue)) + ")") }
            if let collation = query.collation { parts.append(".collation(" + chained(document(collation)) + ")") }
            // The shell refuses allowDiskUse without a sort, the only part of a find it affects.
            if let allowDiskUse = query.allowDiskUse, find.sort != nil { parts.append(.text(".allowDiskUse(\(allowDiskUse))")) }
            if let maxTimeMS = query.maxTimeMS { parts.append(.text(".maxTimeMS(\(maxTimeMS))")) }
            if let comment = query.comment { parts.append(.text(".comment(" + quoted(comment) + ")")) }
            return .concat(parts)
        case .aggregate(let pipeline):
            var parts: [CodeLayout] = [.text(collection + ".aggregate("), array(pipeline.map(BSONValue.document))]
            let options = aggregateOptions(query)
            if !options.isEmpty { parts.append(", " + document(options)) }
            parts.append(.text(")"))
            return .concat(parts)
        }
    }

    /// A cursor method's argument, on one line whenever it fits a line by itself. The methods
    /// follow each other on the line after `find(…)` (a line starting with `.` would end the
    /// statement early in the shell), so a document breaks only when it's long on its own.
    private static func chained(_ argument: CodeLayout) -> CodeLayout {
        let flat = argument.flatText
        return flat.count <= renderer.width && !flat.contains("\n") ? .text(flat) : argument
    }

    /// An aggregation's options as the document `aggregate(pipeline, options)` takes.
    static func aggregateOptions(_ query: QueryCodeQuery) -> BSONDocument {
        var options = BSONDocument()
        if let allowDiskUse = query.allowDiskUse { options.append("allowDiskUse", .bool(allowDiskUse)) }
        if let collation = query.collation { options.append("collation", .document(collation)) }
        if let hint = query.hint { options.append("hint", hint.bsonValue) }
        if let maxTimeMS = query.maxTimeMS { options.append("maxTimeMS", .integer(maxTimeMS)) }
        if let comment = query.comment { options.append("comment", .string(comment)) }
        return options
    }

    // MARK: Values

    static func value(_ value: BSONValue) -> CodeLayout {
        switch value {
        case .document(let document): self.document(document)
        case .array(let elements): array(elements)
        case .javascriptWithScope(let code, let scope): "Code(" + quoted(code) + ", " + document(scope) + ")"
        default: .text(leafText(value))
        }
    }

    static func leafText(_ value: BSONValue) -> String {
        switch value {
        // -0.0 stays as it is: the shell keeps a negative zero a Double.
        case .double(let double) where QueryCodeText.isWholeNumber(double) && !(double == 0 && double.sign == .minus):
            "Double(" + QueryCodeText.wholeNumberText(double) + ")"
        case .int64(let int):
            "NumberLong(\"\(int)\")"
        case .string(let string): quoted(string)
        case .javascript(let code): "Code(" + quoted(code) + ")"
        case .symbol(let symbol): "BSONSymbol(" + quoted(symbol) + ")"
        case .dbPointer(let namespace, let id): "DBPointer(" + quoted(namespace) + ", ObjectId(\"\(id.hex)\"))"
        case .regex(let regex) where !isExactLiteral(regex):
            "BSONRegExp(" + quoted(regex.pattern) + ", " + quoted(regex.options) + ")"
        default:
            ShellSyntaxFormatter.leafText(value)
        }
    }

    /// Whether `/pattern/flags` reaches the server unchanged from the MongoDB shell, where it's a
    /// JavaScript regular expression: only the `i` and `m` flags survive (the others are dropped
    /// or changed), the pattern must be one JavaScript accepts (no `(?i)` or possessive `a++`), and
    /// it must need no escaping inside the slashes. Any other regex is `BSONRegExp("…", "…")`.
    static func isExactLiteral(_ regex: BSONRegex) -> Bool {
        guard regex.options.allSatisfy({ $0 == "i" || $0 == "m" }),
              ShellSyntaxFormatter.leafText(.regex(regex)).hasPrefix("/"),
              !regex.pattern.unicodeScalars.contains(where: QueryCodeText.needsEscape) else { return false }
        let scalars = Array(regex.pattern.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            let next = index + 1 < scalars.count ? scalars[index + 1] : nil
            if scalar == "\\" {
                index += 2
                continue
            }
            // JavaScript has (?: (?= (?! and (?<…; PCRE has more, such as (?i) and (?>…).
            if scalar == "(", next == "?" {
                let after = index + 2 < scalars.count ? scalars[index + 2] : nil
                guard let after, [":", "=", "!", "<"].contains(after) else { return false }
            }
            // A possessive quantifier, which JavaScript reads as nothing to repeat.
            if ["+", "*", "?", "}"].contains(scalar), next == "+" { return false }
            index += 1
        }
        return true
    }

    static func document(_ document: BSONDocument) -> CodeLayout {
        .bracketed("{", document.map { key($0.key) + ": " + value($0.value) }, "}", padded: true)
    }

    /// A bare identifier when the name is one (`_id`, `$gte`), quoted otherwise.
    static func key(_ name: String) -> String {
        ShellSyntaxFormatter.isIdentifier(name) ? name : quoted(name)
    }

    /// Double-quoted with the escapes shell syntax reads, invisible characters included, so a byte
    /// order mark or a right-to-left override can't hide in the code.
    static func quoted(_ text: String) -> String {
        JavaScriptQueryCode.string(text)
    }

    static func array(_ elements: [BSONValue]) -> CodeLayout {
        .bracketed("[", elements.map(value), "]")
    }
}
