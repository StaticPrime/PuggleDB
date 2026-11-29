import Foundation

// MARK: Parameters

/// A query parameter the builder writes (`PARAMS … name value`): a vector’s bytes or a shape’s WKT.
public struct RedisQueryBuilderParameter: Hashable, Sendable {
    /// The parameter’s name, as the query refers to it (`$vec`).
    public var name: String
    /// Its bytes, sent as they are.
    public var value: Data
    /// A vector’s number type; nil for a shape.
    public var vectorType: RedisIndexVectorType?

    public init(name: String, value: Data, vectorType: RedisIndexVectorType? = nil) {
        self.name = name
        self.value = value
        self.vectorType = vectorType
    }

    /// Whether it holds a vector (shown collapsed in previews).
    public var isVector: Bool { vectorType != nil }
}

/// Names parameters in the order they’re written: `vec`, `vec2`…; `shape`, `shape2`…
struct RedisQueryBuilderParameterNamer {
    var parameters: [RedisQueryBuilderParameter] = []
    private var counts: [String: Int] = [:]

    mutating func add(_ base: String, _ value: Data, vectorType: RedisIndexVectorType? = nil) -> String {
        let count = (counts[base] ?? 0) + 1
        counts[base] = count
        let name = count == 1 ? base : "\(base)\(count)"
        parameters.append(RedisQueryBuilderParameter(name: name, value: value, vectorType: vectorType))
        return name
    }
}

// MARK: Writing the query

extension RedisQueryBuilder {
    /// The query argument (`@breed:{Pug} @age:[1 5]`, `*` for everything) and the parameters it uses.
    public var query: String { writeQuery().query }

    /// The parameters the query uses, in the order they’re written.
    public var parameters: [RedisQueryBuilderParameter] { writeQuery().parameters }

    /// The dialect the command is written with: the options’ dialect, raised to 2 when the query needs it (vector
    /// searches, shapes, patterns, missing or empty values, parameters).
    public var effectiveDialect: Int {
        let chosen = mode == .search ? options.dialect : aggregateOptions.dialect
        return writeQuery().needsDialect2 ? max(chosen, 2) : max(chosen, 1)
    }

    func writeQuery() -> (query: String, parameters: [RedisQueryBuilderParameter], needsDialect2: Bool) {
        var namer = RedisQueryBuilderParameterNamer()
        var needsDialect2 = false
        var text = write(root, isRoot: true, namer: &namer, needsDialect2: &needsDialect2)
        if let vectorSearch, vectorSearch.isEnabled, let knn = writeKNN(vectorSearch, namer: &namer) {
            needsDialect2 = true
            text = (text.map { "(\($0))" } ?? "*") + knn
        }
        if !namer.parameters.isEmpty { needsDialect2 = true }
        return (text ?? "*", namer.parameters, needsDialect2)
    }

    private func writeKNN(_ search: RedisQueryBuilderVectorSearch, namer: inout RedisQueryBuilderParameterNamer) -> String? {
        guard !search.field.isEmpty, search.k > 0, let bytes = search.vector.bytes else { return nil }
        let name = namer.add("vec", bytes, vectorType: search.vector.dataType)
        var text = "=>[KNN \(search.k) \(RedisSearchSyntax.fieldReference(search.field)) $\(name)"
        if let efRuntime = search.efRuntime { text += " EF_RUNTIME \(efRuntime)" }
        if let alias = search.scoreAlias, !alias.isEmpty { text += " AS \(alias)" }
        return text + "]"
    }

    private func write(_ group: RedisQueryBuilderGroup, isRoot: Bool, namer: inout RedisQueryBuilderParameterNamer, needsDialect2: inout Bool) -> String? {
        guard group.isEnabled else { return nil }
        var parts: [String] = []
        for item in group.items where item.isEnabled {
            switch item {
            case .clause(let clause):
                if let text = write(clause, namer: &namer, needsDialect2: &needsDialect2) { parts.append(text) }
            case .group(let inner):
                if let text = write(inner, isRoot: false, namer: &namer, needsDialect2: &needsDialect2) { parts.append(text) }
            }
        }
        guard !parts.isEmpty else { return nil }
        let joined = parts.joined(separator: group.match == .all ? " " : " | ")
        let flagged = group.isNegated || group.isOptional || group.weight != nil
        if isRoot && !flagged { return joined }
        var text = (group.isNegated ? "-" : group.isOptional ? "~" : "") + "(\(joined))"
        if let weight = group.weight, !group.isNegated { text += Self.attributes([("$weight", RedisSearchSyntax.number(weight))]) }
        return text
    }

    /// ` => { $a: 1; $b: 2 }`.
    static func attributes(_ pairs: [(String, String)]) -> String {
        " => { " + pairs.map { "\($0.0): \($0.1)" }.joined(separator: "; ") + " }"
    }

    /// The clause as query text; nil while it’s incomplete.
    func write(_ clause: RedisQueryBuilderClause, namer: inout RedisQueryBuilderParameterNamer, needsDialect2: inout Bool) -> String? {
        let field = clause.field.flatMap { $0.isEmpty ? nil : RedisSearchSyntax.fieldReference($0) }
        var attributes: [(String, String)] = []
        var body: String
        switch clause.condition {
        case .text(let match):
            guard let text = Self.textBody(match) else { return nil }
            if match.mode == .wildcard { needsDialect2 = true }
            body = field.map { "\($0):\(text)" } ?? text
        case .tag(let match):
            guard let field else { return nil }
            let values = match.nonEmptyValues.map { RedisSearchSyntax.escapeTag($0) + (match.isPrefix ? "*" : "") }
            guard !values.isEmpty else { return nil }
            if match.matchesAll && values.count > 1 {
                body = "(" + values.map { "\(field):{\($0)}" }.joined(separator: " ") + ")"
            } else {
                body = "\(field):{\(values.joined(separator: " | "))}"
            }
        case .numeric(let range):
            guard let field else { return nil }
            let lower = (range.excludesMinimum && range.minimum != nil ? "(" : "") + (range.minimum.map(RedisSearchSyntax.number) ?? "-inf")
            let upper = (range.excludesMaximum && range.maximum != nil ? "(" : "") + (range.maximum.map(RedisSearchSyntax.number) ?? "+inf")
            body = "\(field):[\(lower) \(upper)]"
        case .geo(let radius):
            guard let field, let longitude = radius.longitude, let latitude = radius.latitude, let distance = radius.radius else { return nil }
            body = "\(field):[\(RedisSearchSyntax.number(longitude)) \(RedisSearchSyntax.number(latitude)) \(RedisSearchSyntax.number(distance)) \(radius.unit.rawValue)]"
        case .geoShape(let shape):
            let wkt = shape.wkt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let field, !wkt.isEmpty else { return nil }
            needsDialect2 = true
            let name = namer.add("shape", Data(wkt.utf8))
            body = "\(field):[\(shape.relation.rawValue) $\(name)]"
        case .vectorRange(let range):
            guard let field, let radius = range.radius, let bytes = range.vector.bytes else { return nil }
            needsDialect2 = true
            let name = namer.add("vec", bytes, vectorType: range.vector.dataType)
            body = "\(field):[VECTOR_RANGE \(RedisSearchSyntax.number(radius)) $\(name)]"
            if let alias = range.distanceAlias, !alias.isEmpty { attributes.append(("$YIELD_DISTANCE_AS", alias)) }
            if let epsilon = range.epsilon { attributes.append(("$EPSILON", RedisSearchSyntax.number(epsilon))) }
        case .missing:
            guard let field else { return nil }
            needsDialect2 = true
            body = "ismissing(\(field))"
        case .empty(let type):
            guard let field else { return nil }
            needsDialect2 = true
            body = type == .tag ? "\(field):{\"\"}" : "\(field):\"\""
        }
        if let weight = clause.weight, !clause.isNegated { attributes.append(("$weight", RedisSearchSyntax.number(weight))) }
        let prefix = clause.isNegated ? "-" : clause.isOptional ? "~" : ""
        return prefix + body + (attributes.isEmpty ? "" : Self.attributes(attributes))
    }

    /// A text match without its field: `nap`, `(nap sunbeam)`, `"long walks"`, `bis*`, `*cuit`, `*isc*`, `%naap%`,
    /// `w'bis?uit'`; nil while it has no text.
    static func textBody(_ match: RedisQueryBuilderTextMatch) -> String? {
        let text = match.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        switch match.mode {
        case .words:
            let words = match.words.map(RedisSearchSyntax.escapeTerm)
            return words.count == 1 ? words[0] : "(" + words.joined(separator: " ") + ")"
        case .phrase:
            return RedisSearchSyntax.quotePhrase(text)
        case .prefix:
            return RedisSearchSyntax.escapeTerm(text) + "*"
        case .suffix:
            return "*" + RedisSearchSyntax.escapeTerm(text)
        case .contains:
            return "*" + RedisSearchSyntax.escapeTerm(text) + "*"
        case .fuzzy:
            let marks = String(repeating: "%", count: max(1, min(3, match.fuzziness)))
            return marks + RedisSearchSyntax.escapeTerm(text) + marks
        case .wildcard:
            return RedisSearchSyntax.quoteWildcard(text)
        }
    }
}

// MARK: Writing the command

extension RedisQueryBuilder {
    /// The command’s arguments in groups: the command, index and query first, then one group per option, so previews
    /// can put each on its own line.
    func argumentGroups() -> [[Data]] {
        func d(_ text: String) -> Data { Data(text.utf8) }
        let written = writeQuery()
        var groups: [[Data]] = [[d(mode == .search ? "FT.SEARCH" : "FT.AGGREGATE"), d(index), d(written.query)]]
        switch mode {
        case .search:
            let options = self.options
            if options.noContent { groups.append([d("NOCONTENT")]) }
            if options.verbatim { groups.append([d("VERBATIM")]) }
            if options.noStopwords { groups.append([d("NOSTOPWORDS")]) }
            if options.withScores { groups.append([d("WITHSCORES")]) }
            if options.inOrder { groups.append([d("INORDER")]) }
            if let slop = options.slop { groups.append([d("SLOP"), d(String(slop))]) }
            let returned = options.returnFields.filter { !$0.field.isEmpty }
            if !returned.isEmpty, !options.noContent {
                var fields: [Data] = []
                for field in returned {
                    fields.append(d(field.field))
                    if let alias = field.alias, !alias.isEmpty { fields += [d("AS"), d(alias)] }
                }
                groups.append([d("RETURN"), d(String(fields.count))] + fields)
            }
            if let summarize = options.summarize {
                var group = [d("SUMMARIZE")]
                if !summarize.fields.isEmpty { group += [d("FIELDS"), d(String(summarize.fields.count))] + summarize.fields.map(d) }
                if let fragments = summarize.fragments { group += [d("FRAGS"), d(String(fragments))] }
                if let length = summarize.length { group += [d("LEN"), d(String(length))] }
                if let separator = summarize.separator { group += [d("SEPARATOR"), d(separator)] }
                groups.append(group)
            }
            if let highlight = options.highlight {
                var group = [d("HIGHLIGHT")]
                if !highlight.fields.isEmpty { group += [d("FIELDS"), d(String(highlight.fields.count))] + highlight.fields.map(d) }
                if let open = highlight.openTag, let close = highlight.closeTag { group += [d("TAGS"), d(open), d(close)] }
                groups.append(group)
            }
            if let language = options.language, !language.isEmpty { groups.append([d("LANGUAGE"), d(language)]) }
            if let scorer = options.scorer, !scorer.isEmpty { groups.append([d("SCORER"), d(scorer)]) }
            if let sort = options.sortBy, !sort.field.isEmpty { groups.append([d("SORTBY"), d(sort.field), d(sort.ascending ? "ASC" : "DESC")]) }
            if options.offset != 0 || options.limit != 10 { groups.append([d("LIMIT"), d(String(max(0, options.offset))), d(String(max(0, options.limit)))]) }
            if let timeout = options.timeout { groups.append([d("TIMEOUT"), d(String(timeout))]) }
        case .aggregate:
            let options = aggregateOptions
            if options.verbatim { groups.append([d("VERBATIM")]) }
            if options.addScores { groups.append([d("ADDSCORES")]) }
            if let scorer = options.scorer, !scorer.isEmpty { groups.append([d("SCORER"), d(scorer)]) }
            for step in pipeline where step.isEnabled {
                groups += Self.write(step.operation).map { $0.map(d) }
            }
            if let cursor = options.cursor {
                var group = [d("WITHCURSOR")]
                if let count = cursor.count { group += [d("COUNT"), d(String(count))] }
                if let maxIdle = cursor.maxIdle { group += [d("MAXIDLE"), d(String(maxIdle))] }
                groups.append(group)
            }
            if let timeout = options.timeout { groups.append([d("TIMEOUT"), d(String(timeout))]) }
        }
        if !written.parameters.isEmpty {
            groups.append([d("PARAMS"), d(String(written.parameters.count * 2))] + written.parameters.flatMap { [d($0.name), $0.value] })
        }
        groups.append([d("DIALECT"), d(String(effectiveDialect))])
        return groups
    }

    /// A pipeline step’s argument groups; empty while it’s incomplete. A GROUPBY’s reducers each get a group.
    static func write(_ operation: RedisAggregateOperation) -> [[String]] {
        func property(_ name: String) -> String { name.hasPrefix("$") || name.hasPrefix("@") ? name : "@" + name }
        switch operation {
        case .load(let load):
            if load.all { return [["LOAD", "*"]] }
            var fields: [String] = []
            for field in load.fields where !field.property.isEmpty {
                fields.append(property(field.property))
                if let alias = field.alias, !alias.isEmpty { fields += ["AS", alias] }
            }
            return fields.isEmpty ? [] : [["LOAD", String(fields.count)] + fields]
        case .groupBy(let group):
            let properties = group.properties.filter { !$0.isEmpty }.map(property)
            var groups = [["GROUPBY", String(properties.count)] + properties]
            for reducer in group.reducers {
                guard let arguments = reducerArguments(reducer, property: property) else { continue }
                var line = ["REDUCE", reducer.function.rawValue, String(arguments.count)] + arguments
                if let alias = reducer.alias, !alias.isEmpty { line += ["AS", alias] }
                groups.append(line)
            }
            return groups
        case .apply(let apply):
            let expression = apply.expression.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expression.isEmpty, !apply.alias.isEmpty else { return [] }
            return [["APPLY", expression, "AS", apply.alias]]
        case .filter(let expression):
            let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [["FILTER", trimmed]]
        case .sortBy(let sort):
            let keys = sort.keys.filter { !$0.property.isEmpty }
            guard !keys.isEmpty else { return [] }
            var line = ["SORTBY", String(keys.count * 2)] + keys.flatMap { [property($0.property), $0.ascending ? "ASC" : "DESC"] }
            if let max = sort.max { line += ["MAX", String(max)] }
            return [line]
        case .limit(let offset, let count):
            return [["LIMIT", String(max(0, offset)), String(max(0, count))]]
        }
    }

    /// A reducer’s arguments after its count; nil while it’s incomplete.
    static func reducerArguments(_ reducer: RedisAggregateReducer, property: (String) -> String) -> [String]? {
        if reducer.function == .count { return [] }
        guard let name = reducer.property, !name.isEmpty else { return nil }
        switch reducer.function {
        case .quantile:
            guard let quantile = reducer.quantile else { return nil }
            return [property(name), RedisArgument.text(quantile)]
        case .randomSample:
            guard let size = reducer.sampleSize else { return nil }
            return [property(name), String(size)]
        case .firstValue:
            var arguments = [property(name)]
            if let orderBy = reducer.orderBy, !orderBy.isEmpty {
                arguments += ["BY", property(orderBy)]
                if let ascending = reducer.orderAscending { arguments.append(ascending ? "ASC" : "DESC") }
            }
            return arguments
        default:
            return [property(name)]
        }
    }

    /// The command to run, with vector blobs and shapes as raw bytes in `PARAMS`.
    public var command: RedisCommand {
        RedisCommand(arguments: argumentGroups().flatMap { $0 })
    }

    /// The command as one line that `RedisCommandLine.split` reads back exactly (binary vectors written with `\x`
    /// escapes): what’s saved, copied and opened in the editor.
    public var line: String { command.description }

    /// The command on several lines for the preview: the query on the first line, then each option on an indented
    /// line of its own. With `collapsingVectors`, vector parameters show as `<vector: 8 × FLOAT32>` rather than their
    /// bytes (the preview is then for reading only; `line` is what runs).
    public func formattedLines(collapsingVectors: Bool = true) -> [String] {
        var types: [Data: RedisIndexVectorType] = [:]
        for parameter in parameters { if let type = parameter.vectorType { types[Data(parameter.name.utf8)] = type } }
        return argumentGroups().enumerated().map { index, group in
            var pieces: [String] = []
            var position = 0
            let isParameters = group.first == Data("PARAMS".utf8)
            while position < group.count {
                let argument = group[position]
                pieces.append(RedisCommandLine.quote(argument))
                if collapsingVectors, isParameters, position >= 2, position.isMultiple(of: 2), let type = types[argument], position + 1 < group.count {
                    pieces.append("<vector: \(group[position + 1].count / type.byteCount) × \(type.rawValue)>")
                    position += 2
                    continue
                }
                position += 1
            }
            return (index == 0 ? "" : "  ") + pieces.joined(separator: " ")
        }
    }

    /// `FT.EXPLAIN index query [PARAMS …] DIALECT n`: the server’s plan for the query, and a cheap check that it
    /// reads it.
    public var explainCommand: RedisCommand {
        let groups = argumentGroups()
        var arguments = [Data("FT.EXPLAIN".utf8)] + groups[0].dropFirst()
        for group in groups.dropFirst() where group.first == Data("PARAMS".utf8) || group.first == Data("DIALECT".utf8) {
            arguments += group
        }
        return RedisCommand(arguments: arguments)
    }

    /// `FT.PROFILE index SEARCH|AGGREGATE [LIMITED] QUERY …` for the command.
    public func profileCommand(limited: Bool = false) -> RedisCommand {
        RedisSearch.profileCommand(for: command, limited: limited) ?? command
    }

    /// Checks the query with the server (`FT.EXPLAIN`, which runs nothing): nil when the server reads it, else its
    /// error with advice.
    public func validateOnServer(session: any RedisSession) async -> RedisSearchError? {
        do {
            _ = try await RedisSearch.explain(explainCommand, session: session)
            return nil
        } catch let error as RedisSearchError {
            return error
        } catch {
            return RedisSearchError(RedisError(message: "ERR \(error.localizedDescription)"))
        }
    }
}
