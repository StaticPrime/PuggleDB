import Foundation

/// One stage of a pipeline being edited: its operator and its body in shell syntax (`{ status: "A" }`, `10`,
/// `"$tags"`), with a switch that leaves it out of the pipeline and an optional name of its own.
public struct PipelineStage: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    /// `$match`, `$group`… or any operator typed by hand.
    public var operatorName: String
    public var body: String
    public var isEnabled: Bool
    /// A name of the stage's own, shown beside its number; empty for none.
    public var name: String

    public init(id: UUID = UUID(), operatorName: String, body: String, isEnabled: Bool = true, name: String = "") {
        self.id = id
        self.operatorName = operatorName
        self.body = body
        self.isEnabled = isEnabled
        self.name = name
    }

    /// A stage from its document (`{ $match: { … } }`), its body written out as shell syntax.
    public init(document: BSONDocument) {
        let element = document.elements.first
        self.init(operatorName: element?.key ?? "$match", body: element.map { Self.bodyText($0.value) } ?? "{}")
    }

    /// A body as the stage editor shows it: documents laid out on lines, other values on one.
    public static func bodyText(_ value: BSONValue) -> String {
        if case .document(let document) = value { return ShellSyntax.formatPretty(document) }
        return ShellSyntax.format(value)
    }

    /// The stage as the server takes it: `{ <operator>: <body> }`.
    public func document() throws(PipelineStageError) -> BSONDocument {
        let operatorName = operatorName.trimmingCharacters(in: .whitespaces)
        guard operatorName.hasPrefix("$"), operatorName.count > 1 else {
            throw PipelineStageError(stageID: id, message: "Choose the stage’s operator, such as $match.", utf16Offset: nil)
        }
        do {
            let value = try ShellSyntax.parseValue(body)
            return BSONDocument(elements: [BSONElement(key: operatorName, value: value)])
        } catch {
            throw PipelineStageError(stageID: id, message: error.message, utf16Offset: error.utf16Offset)
        }
    }

    /// Whether the stage writes the pipeline's results to a collection (`$out`, `$merge`).
    public var writes: Bool { ["$out", "$merge"].contains(operatorName.trimmingCharacters(in: .whitespaces)) }
}

/// A stage whose body doesn't parse (or has no operator): which stage, why, and where in its body.
public struct PipelineStageError: Error, Hashable, Sendable, LocalizedError {
    public var stageID: UUID
    public var message: String
    /// UTF-16 offset of the problem in the stage's body, for selecting it.
    public var utf16Offset: Int?

    public init(stageID: UUID, message: String, utf16Offset: Int?) {
        self.stageID = stageID
        self.message = message
        self.utf16Offset = utf16Offset
    }

    public var errorDescription: String? { message }
}

/// Text that isn't a pipeline: neither `[ … ]` nor a `….aggregate([ … ])` call.
public struct PipelineParseError: Error, Hashable, Sendable, LocalizedError {
    public var message: String

    public init(message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// An aggregation as the aggregation editor holds it: its stages (switched on or off, named or not) and its options.
/// What's saved in the query library is this, so a reopened aggregation looks as it was left.
public struct AggregationQuery: Hashable, Sendable, Codable {
    public var stages: [PipelineStage]
    public var options: AggregateOptions

    public init(stages: [PipelineStage] = [], options: AggregateOptions = AggregateOptions()) {
        self.stages = stages
        self.options = options
    }

    /// The switched-on stages as documents: all of them, or those before the stage at `index` (with it, when
    /// `including`), which is what a stage's input and output show.
    public func pipeline(through index: Int? = nil, including: Bool = true) throws(PipelineStageError) -> [BSONDocument] {
        let end = index.map { min(including ? $0 + 1 : $0, stages.count) } ?? stages.count
        var documents: [BSONDocument] = []
        for stage in stages.prefix(max(end, 0)) where stage.isEnabled {
            documents.append(try stage.document())
        }
        return documents
    }

    /// Every stage's problem, by stage, without stopping at the first.
    public var problems: [UUID: PipelineStageError] {
        var problems: [UUID: PipelineStageError] = [:]
        for stage in stages {
            do {
                _ = try stage.document()
            } catch {
                problems[stage.id] = error
            }
        }
        return problems
    }

    /// Whether the switched-on pipeline ends by writing its results (`$out`, `$merge`).
    public var writes: Bool { stages.last(where: \.isEnabled)?.writes ?? false }

    /// The switched-on pipeline as shell syntax, one stage to a line: `[ { $match: … }, … ]`.
    public func text() throws(PipelineStageError) -> String {
        let documents = try pipeline()
        guard !documents.isEmpty else { return "[]" }
        return "[\n" + documents.map { "  " + ShellSyntax.format(.document($0)) }.joined(separator: ",\n") + "\n]"
    }

    /// The aggregation as a shell statement: `db.getCollection("orders").aggregate([ … ], { … })`.
    public func shellStatement(collection: String) throws(PipelineStageError) -> String {
        var arguments = try text()
        let options = options.document
        if !options.isEmpty { arguments += ", " + ShellSyntax.format(.document(options)) }
        return "db.getCollection(\(ShellSyntax.format(.string(collection)))).aggregate(\(arguments))"
    }

    /// A find written as stages, as the collection tab's Open in Aggregation Editor makes them: `$match`, `$sort`,
    /// `$skip`, `$limit` and `$project`, with the find's hint and collation as options.
    public init(find spec: QuerySpec) {
        var stages: [PipelineStage] = [PipelineStage(operatorName: "$match", body: PipelineStage.bodyText(.document(spec.filter)))]
        if let sort = spec.sort, !sort.isEmpty { stages.append(PipelineStage(operatorName: "$sort", body: PipelineStage.bodyText(.document(sort)))) }
        if spec.skip > 0 { stages.append(PipelineStage(operatorName: "$skip", body: String(spec.skip))) }
        if let limit = spec.limit, limit > 0 { stages.append(PipelineStage(operatorName: "$limit", body: String(limit))) }
        if let projection = spec.projection, !projection.isEmpty {
            stages.append(PipelineStage(operatorName: "$project", body: PipelineStage.bodyText(.document(projection))))
        }
        self.init(stages: stages, options: AggregateOptions(allowDiskUse: spec.allowDiskUse, collation: spec.collation, hint: spec.hint))
    }

    /// Reads a pipeline from text: `[ … ]`, or a call such as `db.orders.aggregate([ … ], { allowDiskUse: true })`
    /// or `db.getCollection("orders").aggregate(…)`, which also gives the collection it names. Each of the pipeline's
    /// stages becomes a stage, and the call's options become the options.
    public static func parse(_ text: String) throws(PipelineParseError) -> (query: AggregationQuery, collection: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ";"))
        var collection: String?
        var arguments: [String]
        if trimmed.hasPrefix("[") {
            arguments = [trimmed]
        } else {
            guard let call = trimmed.range(of: #"\.aggregate\s*\("#, options: .regularExpression) else {
                throw PipelineParseError(message: "That isn’t a pipeline: paste [ { $match: … }, … ] or a db.collection.aggregate([ … ]) statement.")
            }
            collection = Self.collectionName(in: String(trimmed[..<call.lowerBound]))
            arguments = try Self.arguments(String(trimmed[call.upperBound...]))
        }
        guard let first = arguments.first else { return (AggregationQuery(), collection) }
        let stages: [PipelineStage]
        do {
            guard case .array(let values) = try ShellSyntax.parseValue(first) else {
                throw PipelineParseError(message: "A pipeline is a list of stages: [ { $match: … }, … ].")
            }
            stages = try values.map { value throws(PipelineParseError) in
                guard case .document(let document) = value, document.count == 1, document.keys.first?.hasPrefix("$") == true else {
                    throw PipelineParseError(message: "Each stage is a document with one operator, such as { $match: { … } }.")
                }
                return PipelineStage(document: document)
            }
        } catch let error as PipelineParseError {
            throw error
        } catch let error as ShellSyntaxError {
            throw PipelineParseError(message: "The pipeline doesn’t read: \(error.message) (line \(error.line), column \(error.column)).")
        } catch {
            throw PipelineParseError(message: error.localizedDescription)
        }
        var options = AggregateOptions()
        if arguments.count > 1 {
            guard case .document(let document)? = try? ShellSyntax.parseValue(arguments[1]) else {
                throw PipelineParseError(message: "The aggregation’s options don’t read as a document.")
            }
            options = AggregateOptions(document: document)
        }
        return (AggregationQuery(stages: stages, options: options), collection)
    }

    /// The collection a call names before `.aggregate(`: `db.orders`, `db["orders"]`, `db.getCollection("orders")`.
    private static func collectionName(in receiver: String) -> String? {
        let receiver = receiver.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [#"getCollection\(\s*["'](.+?)["']\s*\)$"#, #"\[\s*["'](.+?)["']\s*\]$"#, #"\bdb\.([A-Za-z_$][\w$]*)$"#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: receiver, range: NSRange(receiver.startIndex..., in: receiver)),
                  let range = Range(match.range(at: 1), in: receiver) else { continue }
            return String(receiver[range])
        }
        return nil
    }

    /// The top-level arguments of a call, from just after its `(` to its `)`, skipping strings, regular expressions
    /// and comments.
    private static func arguments(_ text: String) throws(PipelineParseError) -> [String] {
        var arguments: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        var escaped = false
        var inRegex = false
        var previousSignificant: Character = "("
        var characters = Array(text)[...]
        while let character = characters.popFirst() {
            if let open = quote {
                current.append(character)
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == open { quote = nil }
                continue
            }
            if inRegex {
                current.append(character)
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "/" { inRegex = false }
                continue
            }
            switch character {
            case "\"", "'", "`":
                quote = character
                current.append(character)
            case "/" where characters.first == "/":
                while let next = characters.first, next != "\n" { characters.removeFirst() }
            case "/" where characters.first == "*":
                characters.removeFirst()
                while let next = characters.popFirst() {
                    if next == "*", characters.first == "/" { characters.removeFirst(); break }
                }
            case "/" where "(,:[{=!&|?;".contains(previousSignificant):
                inRegex = true
                current.append(character)
            case "(", "[", "{":
                depth += 1
                current.append(character)
            case ")" where depth == 0:
                let last = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !last.isEmpty { arguments.append(last) }
                return arguments
            case ")", "]", "}":
                depth -= 1
                current.append(character)
            case "," where depth == 0:
                arguments.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
            default:
                current.append(character)
            }
            if !character.isWhitespace { previousSignificant = character }
        }
        throw PipelineParseError(message: "The aggregate( call isn’t closed with a ).")
    }
}

// MARK: Options as documents, and stored

extension AggregateOptions {
    /// The options as an aggregate call writes them: `{ allowDiskUse: true, collation: { … }, hint: "…" }`.
    public var document: BSONDocument {
        var document = BSONDocument()
        if let allowDiskUse { document["allowDiskUse"] = .bool(allowDiskUse) }
        if let collation { document["collation"] = .document(collation) }
        if let hint { document["hint"] = hint.bsonValue }
        if let maxTimeMS { document["maxTimeMS"] = .integer(maxTimeMS) }
        if let comment { document["comment"] = .string(comment) }
        return document
    }

    /// The options an aggregate call's second argument sets; others are left out.
    public init(document: BSONDocument) {
        self.init()
        if case .bool(let flag)? = document["allowDiskUse"] { allowDiskUse = flag }
        if case .document(let collation)? = document["collation"] { self.collation = collation }
        switch document["hint"] {
        case .string(let name)?: hint = .indexName(name)
        case .document(let pattern)?: hint = .keyPattern(pattern)
        default: break
        }
        maxTimeMS = document["maxTimeMS"]?.exactInteger
        comment = document["comment"]?.stringValue
    }
}

/// Collations are stored as canonical Extended JSON strings, as in `QuerySpec`.
extension AggregateOptions: Codable {
    private enum CodingKeys: String, CodingKey {
        case allowDiskUse, collation, hint, maxTimeMS, comment
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            allowDiskUse: try container.decodeIfPresent(Bool.self, forKey: .allowDiskUse),
            collation: try container.decodeIfPresent(String.self, forKey: .collation).map { try ExtendedJSON.parseStoredDocument($0) },
            hint: try container.decodeIfPresent(QueryHint.self, forKey: .hint),
            maxTimeMS: try container.decodeIfPresent(Int.self, forKey: .maxTimeMS),
            comment: try container.decodeIfPresent(String.self, forKey: .comment)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(allowDiskUse, forKey: .allowDiskUse)
        try container.encodeIfPresent(collation.map(ExtendedJSON.canonicalString), forKey: .collation)
        try container.encodeIfPresent(hint, forKey: .hint)
        try container.encodeIfPresent(maxTimeMS, forKey: .maxTimeMS)
        try container.encodeIfPresent(comment, forKey: .comment)
    }
}
