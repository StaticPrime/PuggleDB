import Foundation

/// A `$jsonSchema` filter, parsed once, as MongoDB 8.0 runs JSON Schema draft 4 with its BSON additions.
///
/// Keywords: `bsonType` and `type` (JSON's types; "integer" isn't supported, as in MongoDB), `enum`, `required`,
/// `properties`, `patternProperties`, `additionalProperties` (a boolean or a schema), `minProperties`,
/// `maxProperties`, `dependencies`, `minimum` and `maximum` with draft 4's boolean `exclusiveMinimum` and
/// `exclusiveMaximum`, `multipleOf` (worked out in decimal, as MongoDB does), `minLength` and `maxLength` (in code
/// points), `pattern`, `items` (a schema or an array of them) with `additionalItems`, `minItems`, `maxItems`,
/// `uniqueItems`, `allOf`, `anyOf`, `oneOf`, `not`, `encrypt` (the value must be encrypted, binary subtype 6), and
/// `title` and `description`, which change nothing. `$ref`, `$schema`, `default`, `definitions`, `format` and `id`
/// get the server's "not currently supported" error, other names its "Unknown $jsonSchema keyword".
///
/// As in JSON Schema, a keyword about one kind of value passes every other kind: `minimum` passes a string, `required`
/// an array. `enum` and `uniqueItems` compare numbers by value and documents without regard to their fields' order.
/// A property's name may be a dotted path, followed into embedded documents and arrays of them; the property passes
/// when it's missing or any value found there passes.
///
/// A failing schema's `title` and `description` are repeated in the failure details, as MongoDB repeats them.
struct JSONSchema: Sendable {
    fileprivate let keywords: [Keyword]
    /// The schema's `title` and `description`, those it has.
    let annotations: BSONDocument

    /// Parses a `$jsonSchema` operand. Throws the server's errors for a malformed or unsupported schema.
    init(_ value: BSONValue) throws(ServerError) {
        guard case .document(let schema) = value else { throw .typeMismatch("$jsonSchema must be an object") }
        try self.init(schema: schema)
    }

    private init(schema: BSONDocument) throws(ServerError) {
        keywords = try Self.parse(schema)
        annotations = BSONDocument(elements: schema.filter { ($0.key == "title" || $0.key == "description") && $0.value.type == .string })
    }

    /// `entry` with the schema's title and description after its first `leading` fields, where MongoDB puts them.
    func annotating(_ entry: BSONDocument, after leading: Int = 1) -> BSONDocument {
        guard !annotations.isEmpty else { return entry }
        return BSONDocument(elements: Array(entry.elements.prefix(leading)) + annotations.elements + Array(entry.elements.dropFirst(leading)))
    }

    /// Whether a value (the document, for a filter) passes the schema.
    func matches(_ value: BSONValue) -> Bool {
        keywords.allSatisfy { $0.matches(value) }
    }

    /// Why a value doesn't pass, as `errInfo.details.schemaRulesNotSatisfied` lists it: one entry per rule it fails,
    /// types first, then properties before `required`, then the rest in the schema's order.
    func failures(_ value: BSONValue) -> [BSONDocument] {
        keywords.enumerated()
            .filter { !$0.element.matches(value) }
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .map { $0.element.failure(value) }
    }

    // MARK: Parsing

    private static let unsupported: Set<String> = ["$ref", "$schema", "default", "definitions", "format", "id"]
    private static let jsonTypes: Set<String> = ["object", "array", "number", "boolean", "string", "null"]

    private static func parse(_ schema: BSONDocument) throws(ServerError) -> [Keyword] {
        if schema["type"] != nil, schema["bsonType"] != nil {
            throw .failedToParse("Cannot specify both $jsonSchema keywords 'type' and 'bsonType'")
        }
        if schema["exclusiveMinimum"] != nil, schema["minimum"] == nil {
            throw .failedToParse("$jsonSchema keyword 'minimum' must be a present if exclusiveMinimum is present")
        }
        if schema["exclusiveMaximum"] != nil, schema["maximum"] == nil {
            throw .failedToParse("$jsonSchema keyword 'maximum' must be a present if exclusiveMaximum is present")
        }
        var keywords: [Keyword] = []
        for element in schema {
            let name = element.key
            let value = element.value
            switch name {
            case "bsonType", "type":
                keywords.append(try typeKeyword(name, value))
            case "enum":
                guard case .array(let values) = value else {
                    throw .typeMismatch("$jsonSchema keyword 'enum' must be an array, but found an element of type \(value.type.queryAlias)")
                }
                guard !values.isEmpty else { throw .failedToParse("$jsonSchema keyword 'enum' cannot be an empty array") }
                for (index, entry) in values.enumerated() where values[..<index].contains(where: { $0.isEquivalent(to: entry) }) {
                    throw .failedToParse("$jsonSchema keyword 'enum' array cannot contain duplicate values.")
                }
                keywords.append(.enumeration(values))
            case "required":
                keywords.append(.required(try names(value, keyword: "required")))
            case "properties":
                guard case .document(let properties) = value else { throw .typeMismatch("$jsonSchema keyword 'properties' must be an object") }
                var parsed: [Property] = []
                for property in properties {
                    guard case .document(let nested) = property.value else {
                        throw .typeMismatch("Nested schema for $jsonSchema property '\(property.key)' must be an object")
                    }
                    parsed.append(Property(name: property.key, path: DocumentPath.components(property.key), schema: try JSONSchema(schema: nested)))
                }
                keywords.append(.properties(parsed))
            case "patternProperties":
                keywords.append(.patternProperties(try patternProperties(value)))
            case "additionalProperties":
                let known = Set(schema["properties"]?.documentValue?.keys ?? [])
                let patterns = (try? patternProperties(schema["patternProperties"] ?? .document([:])))?.map(\.regex) ?? []
                keywords.append(.additionalProperties(try additional(value, keyword: "additionalProperties"), known: known, patterns: patterns))
            case "minProperties", "maxProperties", "minLength", "maxLength", "minItems", "maxItems":
                let count = try nonNegativeInteger(value, keyword: name)
                keywords.append(.count(name, count, specified: value))
            case "dependencies":
                keywords.append(.dependencies(try dependencies(value)))
            case "minimum", "maximum":
                guard value.isNumber else { throw .typeMismatch("$jsonSchema keyword '\(name)' must be a number") }
                let exclusiveName = name == "minimum" ? "exclusiveMinimum" : "exclusiveMaximum"
                var exclusive = false
                if let flag = schema[exclusiveName] {
                    guard case .bool(let bool) = flag else { throw .typeMismatch("$jsonSchema keyword '\(exclusiveName)' must be a boolean") }
                    exclusive = bool
                }
                keywords.append(.bound(name, value, exclusive: exclusive))
            case "exclusiveMinimum", "exclusiveMaximum":
                continue
            case "multipleOf":
                guard value.isNumber, let divisor = DecimalNumber(value) else { throw .typeMismatch("$jsonSchema keyword 'multipleOf' must be a number") }
                guard divisor.kind == .finite, !divisor.isZero, !divisor.isNegative else {
                    throw .failedToParse("$jsonSchema keyword 'multipleOf' must have a positive value")
                }
                keywords.append(.multipleOf(value, divisor))
            case "pattern":
                guard case .string(let pattern) = value else { throw .typeMismatch("$jsonSchema keyword 'pattern' must be a string") }
                keywords.append(.pattern(pattern, try CompiledRegex(pattern: pattern, options: "")))
            case "items":
                switch value {
                case .document(let nested):
                    keywords.append(.items(try JSONSchema(schema: nested)))
                case .array(let entries):
                    var tuple: [JSONSchema] = []
                    for entry in entries {
                        guard case .document(let nested) = entry else {
                            throw .typeMismatch("$jsonSchema keyword 'items' requires that each element of the array is an object, but found a \(entry.type.queryAlias)")
                        }
                        tuple.append(try JSONSchema(schema: nested))
                    }
                    let extra = try schema["additionalItems"].map { additional throws(ServerError) in try Self.additional(additional, keyword: "additionalItems") }
                    keywords.append(.tuple(tuple, additional: extra))
                default:
                    throw .typeMismatch("$jsonSchema keyword 'items' must be an array or an object, not \(value.type.queryAlias)")
                }
            case "additionalItems":
                // Only a list of items has additional ones; it's checked with them.
                _ = try additional(value, keyword: "additionalItems")
            case "uniqueItems":
                guard case .bool(let unique) = value else { throw .typeMismatch("$jsonSchema keyword 'uniqueItems' must be a boolean") }
                if unique { keywords.append(.uniqueItems) }
            case "allOf", "anyOf", "oneOf":
                guard case .array(let entries) = value else {
                    throw .typeMismatch("$jsonSchema keyword '\(name)' must be an array, but found an element of type \(value.type.queryAlias)")
                }
                guard !entries.isEmpty else { throw .badValue("$jsonSchema keyword '\(name)' must be a non-empty array") }
                var schemas: [JSONSchema] = []
                for entry in entries {
                    guard case .document(let nested) = entry else {
                        throw .typeMismatch("$jsonSchema keyword '\(name)' must be an array of objects, but found an element of type \(entry.type.queryAlias)")
                    }
                    schemas.append(try JSONSchema(schema: nested))
                }
                keywords.append(.combination(name, schemas))
            case "not":
                guard case .document(let nested) = value else {
                    throw .typeMismatch("$jsonSchema keyword 'not' must be an object, but found an element of type \(value.type.queryAlias)")
                }
                keywords.append(.not(try JSONSchema(schema: nested)))
            case "title", "description":
                guard case .string = value else { throw .typeMismatch("$jsonSchema keyword '\(name)' must be of type string") }
            case "encrypt":
                guard case .document = value else { throw .typeMismatch("$jsonSchema keyword 'encrypt' must be an object") }
                keywords.append(.encrypt)
            case "encryptMetadata":
                throw .unsupported("the $jsonSchema keyword 'encryptMetadata'")
            default:
                if unsupported.contains(name) { throw .failedToParse("$jsonSchema keyword '\(name)' is not currently supported") }
                throw .failedToParse("Unknown $jsonSchema keyword: \(name)")
            }
        }
        return keywords
    }

    private static func typeKeyword(_ name: String, _ value: BSONValue) throws(ServerError) -> Keyword {
        var aliases: [String] = []
        switch value {
        case .string(let alias): aliases = [alias]
        case .array(let entries):
            for entry in entries {
                guard case .string(let alias) = entry else {
                    throw .typeMismatch("$jsonSchema keyword '\(name)' must be either a string or an array of strings")
                }
                aliases.append(alias)
            }
            guard !aliases.isEmpty else { throw .failedToParse("$jsonSchema keyword '\(name)' must name at least one type") }
        default:
            throw .typeMismatch("$jsonSchema keyword '\(name)' must be either a string or an array of strings")
        }
        var matches: [TypeMatch] = []
        for (index, alias) in aliases.enumerated() {
            if aliases[..<index].contains(alias) { throw .failedToParse("$jsonSchema keyword '\(name)' has duplicate value: \(alias)") }
            if name == "type" {
                if alias == "integer" { throw .failedToParse("$jsonSchema type 'integer' is not currently supported.") }
                guard jsonTypes.contains(alias) else { throw .badValue("Unknown type name alias: \(alias)") }
                matches.append(alias == "boolean" ? .type(.bool) : try typeMatch(alias))
            } else {
                matches.append(try typeMatch(alias))
            }
        }
        return .type(name, value, matches)
    }

    private static func typeMatch(_ alias: String) throws(ServerError) -> TypeMatch {
        if alias == "number" { return .number }
        if alias == "missing" {
            throw .badValue("'missing' is not a legal type name. To query for non-existence of a field, use {$exists:false}.")
        }
        guard let type = BSONType.allCases.first(where: { $0.queryAlias == alias }) else { throw .badValue("Unknown type name alias: \(alias)") }
        return .type(type)
    }

    private static func names(_ value: BSONValue, keyword: String) throws(ServerError) -> [String] {
        guard case .array(let entries) = value else {
            throw .typeMismatch("$jsonSchema keyword '\(keyword)' must be an array, but found an element of type \(value.type.queryAlias)")
        }
        guard !entries.isEmpty else { throw .failedToParse("$jsonSchema keyword '\(keyword)' cannot be an empty array") }
        var names: [String] = []
        for entry in entries {
            guard case .string(let name) = entry else {
                throw .typeMismatch("$jsonSchema keyword '\(keyword)' must be an array of strings, but found an element of type \(entry.type.queryAlias)")
            }
            guard !names.contains(name) else { throw .failedToParse("$jsonSchema keyword '\(keyword)' array cannot contain duplicate values") }
            names.append(name)
        }
        return names
    }

    private static func patternProperties(_ value: BSONValue) throws(ServerError) -> [PatternProperty] {
        guard case .document(let patterns) = value else { throw .typeMismatch("$jsonSchema keyword 'patternProperties' must be an object") }
        var parsed: [PatternProperty] = []
        for pattern in patterns {
            let regex: CompiledRegex
            do throws(ServerError) {
                regex = try CompiledRegex(pattern: pattern.key, options: "")
            } catch {
                throw .badValue("Invalid regular expression: \(error.message)")
            }
            guard case .document(let nested) = pattern.value else {
                throw .typeMismatch("Nested schema for $jsonSchema property '\(pattern.key)' must be an object")
            }
            parsed.append(PatternProperty(pattern: pattern.key, regex: regex, schema: try JSONSchema(schema: nested)))
        }
        return parsed
    }

    private static func additional(_ value: BSONValue, keyword: String) throws(ServerError) -> Additional {
        switch value {
        case .bool(let allowed): return .allowed(allowed)
        case .document(let nested): return .schema(try JSONSchema(schema: nested))
        default:
            if keyword == "additionalItems" {
                throw .typeMismatch("$jsonSchema keyword 'additionalItems' must be either an object or a boolean, but got a \(value.type.queryAlias)")
            }
            throw .typeMismatch("$jsonSchema keyword '\(keyword)' must be an object or a boolean")
        }
    }

    private static func dependencies(_ value: BSONValue) throws(ServerError) -> [Dependency] {
        guard case .document(let entries) = value else { throw .typeMismatch("$jsonSchema keyword 'dependencies' must be an object") }
        var parsed: [Dependency] = []
        for entry in entries {
            switch entry.value {
            case .document(let nested):
                parsed.append(Dependency(name: entry.key, required: nil, schema: try JSONSchema(schema: nested)))
            case .array(let values):
                guard !values.isEmpty else {
                    throw .failedToParse("property '\(entry.key)' in $jsonSchema keyword 'dependencies' cannot be an empty array")
                }
                var names: [String] = []
                for value in values {
                    guard case .string(let name) = value else {
                        throw .typeMismatch("array '\(entry.key)' in $jsonSchema keyword 'dependencies' can only contain strings, but found element of type: \(value.type.queryAlias)")
                    }
                    guard !names.contains(name) else {
                        throw .failedToParse("array '\(entry.key)' in $jsonSchema keyword 'dependencies' contains duplicate element: \(name)")
                    }
                    names.append(name)
                }
                parsed.append(Dependency(name: entry.key, required: names, schema: nil))
            default:
                throw .typeMismatch("property '\(entry.key)' in $jsonSchema keyword 'dependencies' must be either an object or an array")
            }
        }
        return parsed
    }

    private static func nonNegativeInteger(_ value: BSONValue, keyword: String) throws(ServerError) -> Int {
        let text = ServerText.value(value)
        guard value.isNumber, let number = NumericValue(value) else {
            throw .failedToParse("Expected a number in: \(keyword): \(text)")
        }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded() else { throw .failedToParse("Expected an integer: \(keyword): \(text)") }
        guard double >= 0 else { throw .failedToParse("Expected a non-negative number in: \(keyword): \(text)") }
        return Int(Swift.min(double, Double(Int32.max)))
    }

    // MARK: Comparing values

    /// Equality as `enum` and `uniqueItems` have it: numbers by value, documents field by field whatever their order,
    /// arrays element by element.
    static func unorderedEquivalent(_ lhs: BSONValue, _ rhs: BSONValue) -> Bool {
        switch (lhs, rhs) {
        case let (.document(left), .document(right)):
            guard left.count == right.count else { return false }
            return left.allSatisfy { element in right[element.key].map { unorderedEquivalent(element.value, $0) } ?? false }
        case let (.array(left), .array(right)):
            return left.count == right.count && zip(left, right).allSatisfy { unorderedEquivalent($0, $1) }
        default:
            return lhs.isEquivalent(to: rhs)
        }
    }
}

// MARK: - Keywords

private struct Property: Sendable {
    let name: String
    let path: [String]
    let schema: JSONSchema
}

private struct PatternProperty: Sendable {
    let pattern: String
    let regex: CompiledRegex
    let schema: JSONSchema
}

private struct Dependency: Sendable {
    let name: String
    /// Fields the document must also have, or…
    let required: [String]?
    /// …a schema the whole document must pass.
    let schema: JSONSchema?
}

private enum Additional: Sendable {
    case allowed(Bool)
    case schema(JSONSchema)
}

private enum Keyword: Sendable {
    case type(String, BSONValue, [TypeMatch])
    case enumeration([BSONValue])
    case required([String])
    case properties([Property])
    case patternProperties([PatternProperty])
    case additionalProperties(Additional, known: Set<String>, patterns: [CompiledRegex])
    /// minProperties, maxProperties, minLength, maxLength, minItems or maxItems.
    case count(String, Int, specified: BSONValue)
    case dependencies([Dependency])
    /// minimum or maximum.
    case bound(String, BSONValue, exclusive: Bool)
    case multipleOf(BSONValue, DecimalNumber)
    case pattern(String, CompiledRegex)
    case items(JSONSchema)
    case tuple([JSONSchema], additional: Additional?)
    case uniqueItems
    /// allOf, anyOf or oneOf.
    case combination(String, [JSONSchema])
    case not(JSONSchema)
    case encrypt

    /// Where its failure is listed: types first, then properties, then `required`, then the rest.
    var rank: Int {
        switch self {
        case .type: 0
        case .properties: 1
        case .required: 2
        default: 3
        }
    }

    func matches(_ value: BSONValue) -> Bool {
        switch self {
        case .type(_, _, let types):
            return types.contains { $0.matches(value) }
        case .enumeration(let values):
            return values.contains { JSONSchema.unorderedEquivalent($0, value) }
        case .required(let names):
            guard case .document(let document) = value else { return true }
            return names.allSatisfy { Self.exists($0, in: document) }
        case .properties(let properties):
            guard case .document(let document) = value else { return true }
            return properties.allSatisfy { property in
                let found = Self.values(property.path, in: document)
                return found.isEmpty || found.contains { property.schema.matches($0) }
            }
        case .patternProperties(let patterns):
            guard case .document(let document) = value else { return true }
            return document.allSatisfy { element in
                patterns.allSatisfy { !$0.regex.matches(element.key) || $0.schema.matches(element.value) }
            }
        case .additionalProperties(let additional, let known, let patterns):
            guard case .document(let document) = value else { return true }
            return Self.additionalFields(document, known: known, patterns: patterns).allSatisfy { element in
                switch additional {
                case .allowed(let allowed): allowed
                case .schema(let schema): schema.matches(element.value)
                }
            }
        case .count(let name, let limit, _):
            guard let size = Self.size(name, value) else { return true }
            return name.hasPrefix("min") ? size >= limit : size <= limit
        case .dependencies(let dependencies):
            guard case .document(let document) = value else { return true }
            return dependencies.allSatisfy { dependency in
                guard Self.exists(dependency.name, in: document) else { return true }
                if let required = dependency.required { return required.allSatisfy { Self.exists($0, in: document) } }
                return dependency.schema?.matches(value) ?? true
            }
        case .bound(let name, let bound, let exclusive):
            guard value.isNumber else { return true }
            if Self.isNaN(value) || Self.isNaN(bound) { return false }
            let order = BSONValue.compare(value, bound)
            if name == "minimum" { return exclusive ? order == .orderedDescending : order != .orderedAscending }
            return exclusive ? order == .orderedAscending : order != .orderedDescending
        case .multipleOf(_, let divisor):
            guard value.isNumber, let number = DecimalNumber(value) else { return true }
            guard number.kind == .finite, let quotient = number.divided(by: divisor) else { return false }
            let whole = quotient.rounded(toPlaces: 0, mode: .towardZero)
            return (number - divisor * whole).isZero
        case .pattern(_, let regex):
            guard case .string(let string) = value else { return true }
            return regex.matches(string)
        case .items(let schema):
            guard case .array(let elements) = value else { return true }
            return elements.allSatisfy { schema.matches($0) }
        case .tuple(let schemas, let additional):
            guard case .array(let elements) = value else { return true }
            for (element, schema) in zip(elements, schemas) where !schema.matches(element) { return false }
            let extra = elements.dropFirst(schemas.count)
            switch additional {
            case .allowed(false)?: return extra.isEmpty
            case .schema(let schema)?: return extra.allSatisfy { schema.matches($0) }
            default: return true
            }
        case .uniqueItems:
            return Self.duplicate(in: value) == nil
        case .combination(let name, let schemas):
            let matching = schemas.filter { $0.matches(value) }.count
            switch name {
            case "allOf": return matching == schemas.count
            case "anyOf": return matching > 0
            default: return matching == 1
            }
        case .not(let schema):
            return !schema.matches(value)
        case .encrypt:
            if case .binary(let binary) = value { return binary.subtype == 6 }
            return false
        }
    }

    /// What MongoDB's `errInfo` says about a value that fails the keyword.
    func failure(_ value: BSONValue) -> BSONDocument {
        switch self {
        case .type(let name, let specified, _):
            return [
                "operatorName": .string(name), "specifiedAs": .document([name: specified]), "reason": .string("type did not match"),
                "consideredValue": value, "consideredType": .string(value.type.queryAlias),
            ]
        case .enumeration(let values):
            return [
                "operatorName": .string("enum"), "specifiedAs": .document(["enum": .array(values)]),
                "reason": .string("value was not found in enum"), "consideredValue": value,
            ]
        case .required(let names):
            guard case .document(let document) = value else { return ["operatorName": .string("required")] }
            let missing = names.filter { !Self.exists($0, in: document) }.sorted { BSONValue.compareUTF8($0, $1) == .orderedAscending }
            return [
                "operatorName": .string("required"), "specifiedAs": .document(["required": .array(names.map(BSONValue.string))]),
                "missingProperties": .array(missing.map(BSONValue.string)),
            ]
        case .properties(let properties):
            guard case .document(let document) = value else { return ["operatorName": .string("properties")] }
            var failing: [BSONValue] = []
            for property in properties {
                let found = Self.values(property.path, in: document)
                guard let first = found.first, !found.contains(where: { property.schema.matches($0) }) else { continue }
                failing.append(.document(property.schema.annotating([
                    "propertyName": .string(property.name),
                    "details": .array(property.schema.failures(first).map(BSONValue.document)),
                ])))
            }
            return ["operatorName": .string("properties"), "propertiesNotSatisfied": .array(failing)]
        case .patternProperties(let patterns):
            guard case .document(let document) = value else { return ["operatorName": .string("patternProperties")] }
            var failing: [BSONValue] = []
            for element in document {
                for pattern in patterns where pattern.regex.matches(element.key) && !pattern.schema.matches(element.value) {
                    failing.append(.document(pattern.schema.annotating([
                        "propertyName": .string(element.key), "regexMatched": .string(pattern.pattern),
                        "details": .array(pattern.schema.failures(element.value).map(BSONValue.document)),
                    ])))
                }
            }
            return ["operatorName": .string("patternProperties"), "details": .array(failing)]
        case .additionalProperties(let additional, let known, let patterns):
            guard case .document(let document) = value else { return ["operatorName": .string("additionalProperties")] }
            let extra = Self.additionalFields(document, known: known, patterns: patterns)
            switch additional {
            case .allowed:
                return [
                    "operatorName": .string("additionalProperties"), "specifiedAs": .document(["additionalProperties": .bool(false)]),
                    "additionalProperties": .array(extra.map { .string($0.key) }),
                ]
            case .schema(let schema):
                let failing = extra.first { !schema.matches($0.value) }
                return schema.annotating([
                    "operatorName": .string("additionalProperties"),
                    "reason": .string("at least one additional property did not match the subschema"),
                    "failingProperty": .string(failing?.key ?? ""),
                    "details": .array(failing.map { schema.failures($0.value).map(BSONValue.document) } ?? []),
                ])
            }
        case .count(let name, _, let specified):
            var failure: BSONDocument = ["operatorName": .string(name), "specifiedAs": .document([name: specified])]
            let size = Self.size(name, value) ?? 0
            switch name {
            case "minProperties", "maxProperties":
                failure.append("reason", .string("specified number of properties was not satisfied"))
                failure.append("numberOfProperties", .integer(size))
            case "minLength", "maxLength":
                failure.append("reason", .string("specified string length was not satisfied"))
                failure.append("consideredValue", value)
            default:
                failure.append("reason", .string("array did not match specified length"))
                failure.append("consideredValue", value)
                failure.append("numberOfItems", .integer(size))
            }
            return failure
        case .dependencies(let dependencies):
            guard case .document(let document) = value else { return ["operatorName": .string("dependencies")] }
            var failing: [BSONValue] = []
            for dependency in dependencies where Self.exists(dependency.name, in: document) {
                if let required = dependency.required {
                    let missing = required.filter { !Self.exists($0, in: document) }
                    if !missing.isEmpty {
                        failing.append(.document(["conditionalProperty": .string(dependency.name), "missingProperties": .array(missing.map(BSONValue.string))]))
                    }
                } else if let schema = dependency.schema, !schema.matches(value) {
                    failing.append(.document(schema.annotating([
                        "conditionalProperty": .string(dependency.name), "details": .array(schema.failures(value).map(BSONValue.document)),
                    ])))
                }
            }
            return ["operatorName": .string("dependencies"), "failingDependencies": .array(failing)]
        case .bound(let name, let bound, let exclusive):
            var specified: BSONDocument = [name: bound]
            if exclusive { specified.append(name == "minimum" ? "exclusiveMinimum" : "exclusiveMaximum", .bool(true)) }
            return [
                "operatorName": .string(name), "specifiedAs": .document(specified), "reason": .string("comparison failed"), "consideredValue": value,
            ]
        case .multipleOf(let specified, _):
            return [
                "operatorName": .string("multipleOf"), "specifiedAs": .document(["multipleOf": specified]),
                "reason": .string("considered value is not a multiple of the specified value"), "consideredValue": value,
            ]
        case .pattern(let pattern, _):
            return [
                "operatorName": .string("pattern"), "specifiedAs": .document(["pattern": .string(pattern)]),
                "reason": .string("regular expression did not match"), "consideredValue": value,
            ]
        case .items(let schema):
            guard case .array(let elements) = value, let index = elements.firstIndex(where: { !schema.matches($0) }) else {
                return ["operatorName": .string("items")]
            }
            return schema.annotating([
                "operatorName": .string("items"), "reason": .string("At least one item did not match the sub-schema"), "itemIndex": .integer(index),
                "details": .array(schema.failures(elements[index]).map(BSONValue.document)),
            ])
        case .tuple(let schemas, let additional):
            guard case .array(let elements) = value else { return ["operatorName": .string("items")] }
            var failing: [BSONValue] = []
            for (index, pair) in zip(elements, schemas).enumerated() where !pair.1.matches(pair.0) {
                failing.append(.document(pair.1.annotating(["itemIndex": .integer(index), "details": .array(pair.1.failures(pair.0).map(BSONValue.document))])))
            }
            if !failing.isEmpty { return ["operatorName": .string("items"), "details": .array(failing)] }
            let extra = Array(elements.dropFirst(schemas.count))
            if case .schema(let schema)? = additional, let index = extra.firstIndex(where: { !schema.matches($0) }) {
                return schema.annotating([
                    "operatorName": .string("additionalItems"), "reason": .string("At least one item did not match the sub-schema"),
                    "itemIndex": .integer(schemas.count + index), "details": .array(schema.failures(extra[index]).map(BSONValue.document)),
                ])
            }
            return [
                "operatorName": .string("additionalItems"), "specifiedAs": .document(["additionalItems": .bool(false)]),
                "reason": .string("found additional items"), "additionalItems": .array(extra),
            ]
        case .uniqueItems:
            return [
                "operatorName": .string("uniqueItems"), "specifiedAs": .document(["uniqueItems": .bool(true)]),
                "reason": .string("found a duplicate item"), "consideredValue": value, "duplicatedValue": Self.duplicate(in: value) ?? .null,
            ]
        case .combination(let name, let schemas):
            let matching = schemas.indices.filter { schemas[$0].matches(value) }
            if name == "oneOf", matching.count > 1 {
                return [
                    "operatorName": .string("oneOf"), "reason": .string("more than one subschema matched"),
                    "matchingSchemaIndexes": .array(matching.map(BSONValue.integer)),
                ]
            }
            let failing = schemas.indices.filter { !matching.contains($0) }.map { index in
                BSONValue.document(schemas[index].annotating(["index": .integer(index), "details": .array(schemas[index].failures(value).map(BSONValue.document))]))
            }
            return ["operatorName": .string(name), "schemasNotSatisfied": .array(failing)]
        case .not:
            return ["operatorName": .string("not"), "reason": .string("child expression matched")]
        case .encrypt:
            return ["operatorName": .string("encrypt"), "reason": .string("value was not encrypted")]
        }
    }

    // MARK: Helpers

    /// The values a property's path reaches: through embedded documents, and arrays of them on the way.
    static func values(_ path: [String], in document: BSONDocument) -> [BSONValue] {
        DocumentPath.candidates(path, in: document, expandingLeafArrays: false).compactMap(\.value)
    }

    static func exists(_ name: String, in document: BSONDocument) -> Bool {
        !values(DocumentPath.components(name), in: document).isEmpty
    }

    static func additionalFields(_ document: BSONDocument, known: Set<String>, patterns: [CompiledRegex]) -> [BSONElement] {
        document.filter { element in !known.contains(element.key) && !patterns.contains { $0.matches(element.key) } }
    }

    /// The size a count keyword measures, or nil when it's about another kind of value.
    static func size(_ keyword: String, _ value: BSONValue) -> Int? {
        switch (keyword, value) {
        case ("minProperties", .document(let document)), ("maxProperties", .document(let document)): document.count
        case ("minLength", .string(let string)), ("maxLength", .string(let string)): string.unicodeScalars.count
        case ("minItems", .array(let elements)), ("maxItems", .array(let elements)): elements.count
        default: nil
        }
    }

    static func duplicate(in value: BSONValue) -> BSONValue? {
        guard case .array(let elements) = value else { return nil }
        for (index, element) in elements.enumerated() where elements[..<index].contains(where: { JSONSchema.unorderedEquivalent($0, element) }) {
            return element
        }
        return nil
    }

    static func isNaN(_ value: BSONValue) -> Bool {
        if case .double(let double)? = NumericValue(value) { return double.isNaN }
        return false
    }
}
