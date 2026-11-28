import Foundation

/// A collection's validation rules as the sample server applies them to inserts, updates (replacements and upserts
/// too) and findAndModify: a document that doesn't pass the validator is refused with MongoDB's
/// DocumentValidationFailure (code 121, "Document failed validation") and an `errInfo` shaped like 8.0's, naming the
/// document and the rules it broke.
///
/// Level `off` and action `warn` let every write through (MongoDB logs a warning for `warn`; the sample server has no
/// log), as does `bypassDocumentValidation: true`. Under `moderate`, an update of a document that didn't pass before
/// isn't checked; inserts and upserts always are. A write that leaves a document unchanged isn't checked either.
struct DocumentValidation {
    let validator: BSONDocument
    private let matcher: QueryMatcher
    private let isModerate: Bool

    /// The rules writes to `collection` must follow; nil when none apply.
    init?(collection: StoredCollection?, bypass: Bool) {
        guard !bypass, let collection, collection.kind == .collection,
              case .document(let validator)? = collection.options["validator"], !validator.isEmpty,
              collection.options["validationLevel"]?.stringValue != "off",
              collection.options["validationAction"]?.stringValue != "warn",
              // A validator the sample server can't run (an `$expr`, say) isn't enforced.
              let matcher = try? QueryMatcher(validator) else { return nil }
        self.validator = validator
        self.matcher = matcher
        isModerate = collection.options["validationLevel"]?.stringValue == "moderate"
    }

    /// Refuses `document` when it doesn't pass. `original` is the document an update changes, nil for an insert.
    func check(_ document: BSONDocument, replacing original: BSONDocument?) throws(DocumentValidationFailure) {
        if isModerate, let original, !matcher.matches(original) { return }
        guard !matcher.matches(document) else { return }
        throw DocumentValidationFailure(errInfo: [
            "failingDocumentId": document["_id"] ?? .null,
            "details": .document(ValidationDetails.details(validator, document)),
        ])
    }

    // MARK: Setting rules

    /// Checks a validator, level and action as `create` and `collMod` do. A validator's parse error is the matcher's,
    /// after "Parsing of collection validator failed :: caused by :: " for `collMod`. A validator MongoDB accepts but
    /// the sample server can't run (one with `$expr`, say) is kept, and not enforced.
    static func checkOptions(_ options: BSONDocument, command: String) throws(ServerError) {
        if let value = options["validator"] {
            guard case .document(let validator) = value else {
                throw .typeMismatch("BSON field '\(command).validator' is the wrong type '\(value.type.queryAlias)', expected type 'object'")
            }
            do throws(ServerError) {
                if let forbidden = Self.forbidden(in: .document(validator)) { throw forbidden }
                _ = try QueryMatcher(validator)
            } catch where error.message.hasPrefix(Self.sampleLimitation) {
                // MongoDB would accept it.
            } catch {
                throw command == "collMod" ? error.prefixed("Parsing of collection validator failed :: caused by :: ") : error
            }
        }
        try checkEnumeration(options["validationLevel"], field: "validationLevel", values: ["off", "strict", "moderate"], command: command)
        try checkEnumeration(options["validationAction"], field: "validationAction", values: ["error", "warn"], command: command)
    }

    /// How `ServerError.unsupported` begins: something MongoDB can do that the sample server can't.
    private static let sampleLimitation = ServerError.unsupported("").message

    /// The refusal for an operator MongoDB never allows in a validator: `$where`, `$text`, and the ones that sort by
    /// distance.
    private static func forbidden(in value: BSONValue) -> ServerError? {
        switch value {
        case .document(let document):
            for element in document {
                switch element.key {
                case "$where", "$text":
                    return .badValue("\(element.key) is not allowed in this context")
                case "$near", "$nearSphere", "$geoNear":
                    return .location(5626500, "$geoNear, $near, and $nearSphere are not allowed in this context, as these operators require sorting geospatial data. If you do not need sort, consider using $geoWithin instead. Check out https://dochub.mongodb.org/core/near-sort-operation and https://dochub.mongodb.org/core/nearSphere-sort-operationfor more details.")
                default:
                    if let refusal = forbidden(in: element.value) { return refusal }
                }
            }
            return nil
        case .array(let elements):
            return elements.lazy.compactMap { forbidden(in: $0) }.first
        default:
            return nil
        }
    }

    private static func checkEnumeration(_ value: BSONValue?, field: String, values: [String], command: String) throws(ServerError) {
        guard let value else { return }
        guard case .string(let text) = value else {
            throw .typeMismatch("BSON field '\(command).\(field)' is the wrong type '\(value.type.queryAlias)', expected type 'string'")
        }
        guard values.contains(text) else { throw .badValue("Enumeration value '\(text)' for field '\(command).\(field)' is not a valid value.") }
    }
}

/// A document the validator refused: what `writeErrors` and findAndModify's refusal report.
struct DocumentValidationFailure: Error {
    let errInfo: BSONDocument

    static let message = "Document failed validation"

    var serverError: ServerError {
        ServerError(code: 121, codeName: "DocumentValidationFailure", message: Self.message)
    }
}

/// Why a document fails a validator, as MongoDB's `errInfo.details` says it: a `$jsonSchema`'s broken rules, or for a
/// query validator the clauses it fails, each with its operator, what was specified, why and the value considered.
/// Several clauses are an `$and` listing the failing ones; `$or` lists them all, `$nor` the ones that matched.
enum ValidationDetails {
    static func details(_ filter: BSONDocument, _ document: BSONDocument) -> BSONDocument {
        let clauses = filter.filter { $0.key != "$comment" }
        if clauses.count == 1 { return clauseDetails(clauses[0], document) }
        let failing = clauses.enumerated().filter { !matches([$0.element], document) }.map { index, clause in
            BSONValue.document(["index": .integer(index), "details": .document(clauseDetails(clause, document))])
        }
        return ["operatorName": .string("$and"), "clausesNotSatisfied": .array(failing)]
    }

    private static func matches(_ clauses: [BSONElement], _ document: BSONDocument) -> Bool {
        (try? QueryMatcher(BSONDocument(elements: clauses)))?.matches(document) ?? true
    }

    private static func clauseDetails(_ clause: BSONElement, _ document: BSONDocument) -> BSONDocument {
        let filters = (clause.value.arrayValue ?? []).compactMap(\.documentValue)
        switch clause.key {
        case "$jsonSchema":
            let schema = try? JSONSchema(clause.value)
            let failures = schema?.failures(.document(document)) ?? []
            let details: BSONDocument = ["operatorName": .string("$jsonSchema"), "schemaRulesNotSatisfied": .array(failures.map(BSONValue.document))]
            return schema?.annotating(details) ?? details
        case "$and", "$or":
            let listed = filters.enumerated().filter { clause.key == "$or" || !matches($0.element.elements, document) }
            return [
                "operatorName": .string(clause.key),
                "clausesNotSatisfied": .array(listed.map { .document(["index": .integer($0.offset), "details": .document(details($0.element, document))]) }),
            ]
        case "$nor":
            let matched = filters.enumerated().filter { matches($0.element.elements, document) }
            return [
                "operatorName": .string("$nor"),
                "clausesSatisfied": .array(matched.map { .document(["index": .integer($0.offset), "details": .document(satisfied($0.element, document))]) }),
            ]
        default:
            return fieldDetails(clause.key, clause.value, document)
        }
    }

    /// A field's condition: one operator's details, or an `$and` of the operators that fail.
    private static func fieldDetails(_ path: String, _ condition: BSONValue, _ document: BSONDocument) -> BSONDocument {
        guard case .document(let operators) = condition, QueryMatcher.isOperatorDocument(operators) else {
            return operatorDetails(path, implicit(condition), condition, document, negated: false, specified: condition)
        }
        let parts = regexFolded(operators)
        if parts.count == 1 { return operatorDetails(path, parts[0].key, parts[0].value, document, negated: false) }
        let failing = parts.enumerated().filter { !matches([BSONElement(key: path, value: .document([$0.element.key: $0.element.value]))], document) }
        return [
            "operatorName": .string("$and"),
            "clausesNotSatisfied": .array(failing.map { index, part in
                .document(["index": .integer(index), "details": .document(operatorDetails(path, part.key, part.value, document, negated: false))])
            }),
        ]
    }

    /// A clause of a `$nor` that matched.
    private static func satisfied(_ filter: BSONDocument, _ document: BSONDocument) -> BSONDocument {
        guard filter.count == 1, let clause = filter.first, !clause.key.hasPrefix("$") else {
            return ["operatorName": .string(filter.keys.first ?? "$and"), "reason": .string("expression matched")]
        }
        if case .document(let operators) = clause.value, QueryMatcher.isOperatorDocument(operators), let first = regexFolded(operators).first {
            return operatorDetails(clause.key, first.key, first.value, document, negated: true)
        }
        return operatorDetails(clause.key, implicit(clause.value), clause.value, document, negated: true, specified: clause.value)
    }

    /// The operators, `$regex` and `$options` folded into one regular expression.
    private static func regexFolded(_ operators: BSONDocument) -> [BSONElement] {
        var parts: [BSONElement] = []
        for element in operators where element.key != "$options" {
            if element.key == "$regex", case .string(let pattern) = element.value {
                let options = operators["$options"]?.stringValue ?? ""
                parts.append(BSONElement(key: "$regex", value: .regex(BSONRegex(pattern: pattern, options: options))))
            } else {
                parts.append(element)
            }
        }
        return parts
    }

    /// The operator a condition without one stands for: equality, or a regular expression's match.
    private static func implicit(_ condition: BSONValue) -> String {
        condition.type == .regex ? "$regex" : "$eq"
    }

    /// One operator's details: why it failed, or with `negated` (inside `$not` or `$nor`) why it matched. `specified`
    /// is the condition as written, `{ <name>: <operand> }` unless given (a regular expression shows as itself).
    private static func operatorDetails(_ path: String, _ name: String, _ operand: BSONValue, _ document: BSONDocument, negated: Bool,
                                        specified: BSONValue? = nil) -> BSONDocument {
        if name == "$not" {
            let inner = operand.documentValue.map(regexFolded)?.first ?? BSONElement(key: "$regex", value: operand)
            return ["operatorName": .string("$not"), "details": .document(operatorDetails(path, inner.key, inner.value, document, negated: true))]
        }
        let written = specified ?? (name == "$regex" ? operand : .document([name: operand]))
        var details: BSONDocument = ["operatorName": .string(name), "specifiedAs": .document([path: written])]
        let considered = DocumentPath.candidates(DocumentPath.components(path), in: document, expandingLeafArrays: false).lazy.compactMap(\.value).first
        if name == "$exists" {
            details.append("reason", .string(considered == nil ? "path does not exist" : "path does exist"))
            return details
        }
        guard let considered else {
            details.append("reason", .string("field was missing"))
            return details
        }
        details.append("reason", .string(reason(name, negated: negated)))
        details.append("consideredValue", considered)
        if name == "$type" { details.append("consideredType", .string(considered.type.queryAlias)) }
        return details
    }

    private static func reason(_ name: String, negated: Bool) -> String {
        switch name {
        case "$eq", "$gt", "$gte", "$lt", "$lte": negated ? "comparison succeeded" : "comparison failed"
        case "$ne": negated ? "comparison failed" : "comparison succeeded"
        case "$in": negated ? "matching value found in array" : "no matching value found in array"
        case "$nin": negated ? "no matching value found in array" : "matching value found in array"
        case "$type": negated ? "type matched" : "type did not match"
        case "$regex": negated ? "regular expression matched" : "regular expression did not match"
        case "$size": negated ? "array length was equal to given size" : "array length was not equal to given size"
        case "$all": negated ? "array contained all specified values" : "array did not contain all specified values"
        case "$elemMatch": negated ? "array satisfied the child predicate" : "array did not satisfy the child predicate"
        case "$mod": negated ? "$mod evaluated to expected remainder" : "$mod did not evaluate to expected remainder"
        default: negated ? "expression matched" : "expression did not match"
        }
    }
}
