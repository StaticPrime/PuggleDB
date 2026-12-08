#if DEBUG
import Foundation
import PuggleDBKit

/// The made-up account's PartiQL: ExecuteStatement, BatchExecuteStatement and ExecuteTransaction over its tables, as
/// DynamoDB answers them.
///
/// - SELECT reads the table or an index (the items that have the index's keys), keeps the items its WHERE clause
///   matches, and pages by `Limit` as DynamoDB does: `Limit` items are read from where the NextToken says, and those
///   that match come back (none, at times, with a NextToken for the rest).
/// - INSERT refuses an item whose key is taken (DuplicateItemException); UPDATE and DELETE need the whole primary key
///   with `=` in their WHERE clause, and the rest of the clause is their condition (ConditionalCheckFailedException,
///   with the item when the request asks); RETURNING sends items back.
/// - A batch answers each statement on its own (its SELECTs need the whole key); a transaction is applied whole or not
///   at all (TransactionCanceledException with a reason per statement), and its EXISTS checks hold or cancel it; an
///   EXISTS check reads one item by its whole key, with a condition besides the key, or the transaction is refused.
/// - ConsumedCapacity comes back when asked: half a unit per item read, one per item written.
nonisolated extension SampleDynamoDB {
    static func consoleAnswer(service: DynamoDBService, target: String, body: Data, state: inout SampleDynamoDBState) -> Data? {
        guard service == .dynamoDB else { return nil }
        let request = json(body)
        switch operation(target) {
        case "ExecuteStatement":
            return SampleDynamoDBPartiQL.executeStatement(request, state: &state)
        case "BatchExecuteStatement":
            return SampleDynamoDBPartiQL.batchExecuteStatement(request, state: &state)
        case "ExecuteTransaction":
            return SampleDynamoDBPartiQL.executeTransaction(request, state: &state)
        default:
            return nil
        }
    }
}

/// How the made-up account runs PartiQL statements on its tables.
nonisolated enum SampleDynamoDBPartiQL {
    /// What a statement did: the items it brings back, the capacity it used, and the table it named.
    struct Answer {
        var items: [DynamoDBItem] = []
        var nextToken: String?
        var units: Double = 0
        var table: String
    }

    /// A statement DynamoDB refused: its code (as a whole request's error), its code in a batch's or transaction's
    /// answer, its message, and the item a failed condition found.
    struct Refusal: Error {
        var code: String
        var statementCode: String
        var message: String
        var item: DynamoDBItem?

        static func validation(_ message: String) -> Refusal {
            Refusal(code: "ValidationException", statementCode: "ValidationError", message: message)
        }

        static func notFound() -> Refusal {
            Refusal(code: "ResourceNotFoundException", statementCode: "ResourceNotFound", message: "Requested resource not found")
        }

        static func conditionFailed(_ item: DynamoDBItem?) -> Refusal {
            Refusal(code: "ConditionalCheckFailedException", statementCode: "ConditionalCheckFailed", message: "The conditional request failed",
                    item: item)
        }

        /// The error reply to a request of one statement.
        var reply: Data {
            if code == "ValidationException" { return SampleDynamoDB.validation(message) }
            var object: [String: Any] = ["__type": "com.amazonaws.dynamodb.v20120810#" + code, "message": message]
            if let item { object["Item"] = SampleDynamoDBPartiQL.json(item) }
            return SampleDynamoDB.reply(object)
        }
    }

    // MARK: The three operations

    static func executeStatement(_ request: [String: Any], state: inout SampleDynamoDBState) -> Data {
        guard let text = request["Statement"] as? String, !text.isEmpty else {
            return SampleDynamoDB.validation("1 validation error detected: Value null at 'statement' failed to satisfy constraint: Member must not be null")
        }
        let parameters = values(request["Parameters"])
        let limit = request["Limit"] as? Int
        let returnsItem = request["ReturnValuesOnConditionCheckFailure"] as? String == "ALL_OLD"
        do {
            let answer = try run(text, parameters: parameters, limit: limit, nextToken: request["NextToken"] as? String, returnsItem: returnsItem,
                                 inTransaction: false, state: &state)
            var reply: [String: Any] = ["Items": answer.items.map(json)]
            if let token = answer.nextToken { reply["NextToken"] = token }
            if request["ReturnConsumedCapacity"] as? String == "TOTAL" || request["ReturnConsumedCapacity"] as? String == "INDEXES" {
                reply["ConsumedCapacity"] = ["TableName": answer.table, "CapacityUnits": answer.units]
            }
            return SampleDynamoDB.reply(reply)
        } catch {
            return error.reply
        }
    }

    static func batchExecuteStatement(_ request: [String: Any], state: inout SampleDynamoDBState) -> Data {
        let statements = request["Statements"] as? [[String: Any]] ?? []
        guard (1...25).contains(statements.count) else {
            return SampleDynamoDB.validation("1 validation error detected: Value at 'statements' failed to satisfy constraint: Member must have length "
                + (statements.isEmpty ? "greater than or equal to 1" : "less than or equal to 25"))
        }
        let parsed = statements.map { DynamoDBPartiQLStatement($0["Statement"] as? String ?? "") }
        let writes = parsed.filter(\.changesData).count
        guard writes == 0 || writes == parsed.count else {
            return SampleDynamoDB.validation("Batch of mixed read and write statements is not supported")
        }
        var responses: [[String: Any]] = []
        var units: [String: Double] = [:]
        for (index, statement) in statements.enumerated() {
            let text = statement["Statement"] as? String ?? ""
            do throws(Refusal) {
                if parsed[index].kind == .select, !pinsWholeKey(parsed[index], parameters: values(statement["Parameters"]), state: state) {
                    throw Refusal.validation("Select statements within BatchExecuteStatement must specify equality conditions on all key attributes")
                }
                let answer = try run(text, parameters: values(statement["Parameters"]), limit: nil, nextToken: nil,
                                     returnsItem: statement["ReturnValuesOnConditionCheckFailure"] as? String == "ALL_OLD", inTransaction: false,
                                     state: &state)
                var response: [String: Any] = ["TableName": answer.table]
                if let item = answer.items.first { response["Item"] = json(item) }
                responses.append(response)
                units[answer.table, default: 0] += answer.units
            } catch {
                var failure: [String: Any] = ["Code": error.statementCode, "Message": error.message]
                if let item = error.item { failure["Item"] = json(item) }
                responses.append(["TableName": parsed[index].table ?? "", "Error": failure])
            }
        }
        var reply: [String: Any] = ["Responses": responses]
        if request["ReturnConsumedCapacity"] as? String == "TOTAL" || request["ReturnConsumedCapacity"] as? String == "INDEXES" {
            reply["ConsumedCapacity"] = units.keys.sorted().map { ["TableName": $0, "CapacityUnits": units[$0] ?? 0] }
        }
        return SampleDynamoDB.reply(reply)
    }

    static func executeTransaction(_ request: [String: Any], state: inout SampleDynamoDBState) -> Data {
        let statements = request["TransactStatements"] as? [[String: Any]] ?? []
        guard (1...100).contains(statements.count) else {
            return SampleDynamoDB.validation("1 validation error detected: Value at 'transactStatements' failed to satisfy constraint: Member must have length "
                + (statements.isEmpty ? "greater than or equal to 1" : "less than or equal to 100"))
        }
        let parsed = statements.map { DynamoDBPartiQLStatement($0["Statement"] as? String ?? "") }
        let selects = parsed.filter { $0.kind == .select }.count
        guard selects == 0 || selects == parsed.count else {
            return SampleDynamoDB.validation("Transaction with mixed read and write statements is not supported")
        }
        var working = state
        var reasons: [[String: Any]] = []
        var items: [[String: Any]] = []
        var units: [String: Double] = [:]
        var cancelled = false
        for (index, statement) in statements.enumerated() {
            do throws(Refusal) {
                if parsed[index].kind == .select, !pinsWholeKey(parsed[index], parameters: values(statement["Parameters"]), state: working) {
                    throw Refusal.validation("Select statements within ExecuteTransaction must specify equality conditions on all key attributes")
                }
                if parsed[index].kind == .exists, !checksOneItem(parsed[index], parameters: values(statement["Parameters"]), state: working) {
                    throw Refusal.validation("Validation failed in TransactStatements[\(index)]: EXISTS() must contain a single item read with additional condition")
                }
                let answer = try run(statement["Statement"] as? String ?? "", parameters: values(statement["Parameters"]), limit: nil, nextToken: nil,
                                     returnsItem: statement["ReturnValuesOnConditionCheckFailure"] as? String == "ALL_OLD", inTransaction: true,
                                     state: &working)
                reasons.append(["Code": "None"])
                items.append(answer.items.first.map { ["Item": json($0)] } ?? [:])
                units[answer.table, default: 0] += answer.units * 2
            } catch where error.code == "ValidationException" {
                return error.reply
            } catch {
                cancelled = true
                var reason: [String: Any] = ["Code": error.statementCode, "Message": error.message]
                if let item = error.item { reason["Item"] = json(item) }
                reasons.append(reason)
            }
        }
        if cancelled {
            let codes = reasons.compactMap { $0["Code"] as? String }.joined(separator: ", ")
            return SampleDynamoDB.reply([
                "__type": "com.amazonaws.dynamodb.v20120810#TransactionCanceledException",
                "Message": "Transaction cancelled, please refer cancellation reasons for specific reasons [\(codes)]",
                "CancellationReasons": reasons,
            ])
        }
        state = working
        var reply: [String: Any] = [:]
        if selects > 0 { reply["Responses"] = items }
        if request["ReturnConsumedCapacity"] as? String == "TOTAL" || request["ReturnConsumedCapacity"] as? String == "INDEXES" {
            reply["ConsumedCapacity"] = units.keys.sorted().map { ["TableName": $0, "CapacityUnits": units[$0] ?? 0] }
        }
        return SampleDynamoDB.reply(reply)
    }

    // MARK: One statement

    /// Runs one statement on the state; throws DynamoDB's refusal.
    static func run(_ text: String, parameters: [DynamoDBValue], limit: Int?, nextToken: String?, returnsItem: Bool, inTransaction: Bool,
                    state: inout SampleDynamoDBState) throws(Refusal) -> Answer {
        let statement = DynamoDBPartiQLStatement(text)
        guard statement.kind != .unknown, statement.problem == nil, let table = statement.table else {
            throw Refusal.validation("Statement wasn't well formed, can't be processed: " + (statement.problem ?? "Unexpected keyword"))
        }
        guard statement.parameterCount == parameters.count else {
            throw Refusal.validation("Number of parameters in request and statement don't match.")
        }
        guard let stored = state.tables[table] else { throw Refusal.notFound() }
        let keys = keyNames(of: stored.description)
        var items = stored.items.compactMap(item(from:))
        switch statement.kind {
        case .select, .exists:
            if statement.kind == .exists, !inTransaction {
                throw Refusal.validation("EXISTS is supported only within a transaction")
            }
            if let index = statement.index {
                guard let indexKeys = indexKeyNames(of: stored.description, index: index) else {
                    throw Refusal.validation("The table does not have the specified index: \(index)")
                }
                items = items.filter { item in indexKeys.allSatisfy { item[$0] != nil } }
            }
            let start = nextToken.flatMap { Data(base64Encoded: $0) }.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
            let window = limit.map { min(start + max($0, 1), items.count) } ?? items.count
            let read = start < items.count ? Array(items[start..<window]) : []
            var found = read.filter { matches(statement.condition, $0, parameters) }
            for order in statement.orderBy.reversed() {
                found.sort { first, second in
                    let comparison = compare(value(at: order.path, in: first), value(at: order.path, in: second))
                    return order.ascending ? comparison == .orderedAscending : comparison == .orderedDescending
                }
            }
            if statement.kind == .exists {
                guard !found.isEmpty else { throw Refusal.conditionFailed(nil) }
                return Answer(units: 0.5, table: table)
            }
            let projected = found.map { project($0, statement.projection, parameters) }
            let token = window < items.count ? Data(String(window).utf8).base64EncodedString() : nil
            return Answer(items: projected, nextToken: token, units: max(Double(read.count) * 0.5, 0.5), table: table)
        case .insert:
            guard case .map(let item)? = statement.item?.value(parameters: parameters) else {
                throw Refusal.validation("Unsupported operation: Inserting a non-tuple value")
            }
            for key in keys where item[key] == nil {
                throw Refusal.validation("One or more parameter values were invalid: Missing the key \(key) in the item")
            }
            if items.contains(where: { existing in keys.allSatisfy { existing[$0] == item[$0] } }) {
                throw Refusal(code: "DuplicateItemException", statementCode: "DuplicateItem", message: "Duplicate primary key exists in table")
            }
            state.tables[table]?.items.append(json(item))
            return Answer(units: 1, table: table)
        case .update, .delete:
            guard let key = wholeKey(statement.condition, keys: keys, parameters: parameters) else {
                throw Refusal.validation("Where clause does not contain a mandatory equality on all key attributes")
            }
            let position = items.firstIndex { existing in keys.allSatisfy { existing[$0] == key[$0] } }
            let old = position.map { items[$0] }
            let checks = statement.condition.map { matches($0, old ?? key, parameters) } ?? true
            if statement.kind == .update {
                guard let old, checks else { throw Refusal.conditionFailed(returnsItem ? old : nil) }
                var new = old
                for assignment in statement.assignments {
                    guard let value = evaluate(assignment.value, in: old, parameters) else {
                        throw Refusal.validation("Unsupported operation: the value of \(assignment.path) can't be worked out")
                    }
                    new = setting(assignment.path, to: value, in: new)
                }
                for path in statement.removals { new = removing(path, from: new) }
                if let position {
                    state.tables[table]?.items[position] = json(new)
                }
                let returned: [DynamoDBItem] = switch statement.returning {
                case "ALL OLD *": [old]
                case "ALL NEW *": [new]
                case "MODIFIED OLD *": [old.only(Set(statement.assignments.map(\.path.attributeName) + statement.removals.map(\.attributeName)))]
                case "MODIFIED NEW *": [new.only(Set(statement.assignments.map(\.path.attributeName)))]
                default: []
                }
                return Answer(items: returned, units: 1, table: table)
            }
            guard checks else { throw Refusal.conditionFailed(returnsItem ? old : nil) }
            if let position { state.tables[table]?.items.remove(at: position) }
            return Answer(items: statement.returning == "ALL OLD *" ? old.map { [$0] } ?? [] : [], units: 1, table: table)
        case .unknown:
            throw Refusal.validation("Statement wasn't well formed, can't be processed: Unexpected keyword")
        }
    }

    /// Whether a SELECT gives its table's whole primary key with `=`, as a batch's and a transaction's must.
    static func pinsWholeKey(_ statement: DynamoDBPartiQLStatement, parameters: [DynamoDBValue], state: SampleDynamoDBState) -> Bool {
        guard let table = statement.table, let stored = state.tables[table], statement.index == nil else { return false }
        return wholeKey(statement.condition, keys: keyNames(of: stored.description), parameters: parameters) != nil
    }

    /// Whether an EXISTS check reads one item, by its whole key, with a condition besides the key, as DynamoDB requires.
    static func checksOneItem(_ statement: DynamoDBPartiQLStatement, parameters: [DynamoDBValue], state: SampleDynamoDBState) -> Bool {
        guard pinsWholeKey(statement, parameters: parameters, state: state), let condition = statement.condition, let table = statement.table,
              let stored = state.tables[table] else { return false }
        func terms(_ condition: DynamoDBPartiQLCondition) -> Int {
            if case .and(let parts) = condition { parts.map(terms).reduce(0, +) } else { 1 }
        }
        return terms(condition) > keyNames(of: stored.description).count
    }

    // MARK: Keys

    static func keyNames(of description: [String: Any]) -> [String] {
        let schema = description["KeySchema"] as? [[String: Any]] ?? []
        let hash = schema.first { $0["KeyType"] as? String == "HASH" }?["AttributeName"] as? String
        let range = schema.first { $0["KeyType"] as? String == "RANGE" }?["AttributeName"] as? String
        return [hash, range].compactMap(\.self)
    }

    static func indexKeyNames(of description: [String: Any], index: String) -> [String]? {
        let indexes = (description["GlobalSecondaryIndexes"] as? [[String: Any]] ?? []) + (description["LocalSecondaryIndexes"] as? [[String: Any]] ?? [])
        guard let found = indexes.first(where: { $0["IndexName"] as? String == index }) else { return nil }
        return keyNames(of: found)
    }

    /// The key a WHERE clause gives with `=` on every key attribute, ANDed with anything else.
    static func wholeKey(_ condition: DynamoDBPartiQLCondition?, keys: [String], parameters: [DynamoDBValue]) -> DynamoDBItem? {
        guard let condition else { return nil }
        var found: [String: DynamoDBValue] = [:]
        func collect(_ condition: DynamoDBPartiQLCondition) {
            switch condition {
            case .and(let parts):
                parts.forEach(collect)
            case .comparison(let left, .equal, let right):
                if let path = left.path, path.isTopLevel, keys.contains(path.attributeName), let value = right.value(parameters: parameters) {
                    found[path.attributeName] = value
                } else if let path = right.path, path.isTopLevel, keys.contains(path.attributeName), let value = left.value(parameters: parameters) {
                    found[path.attributeName] = value
                }
            default:
                break
            }
        }
        collect(condition)
        guard keys.allSatisfy({ found[$0] != nil }) else { return nil }
        return DynamoDBItem(keys.map { DynamoDBAttribute(name: $0, value: found[$0]!) })
    }

    // MARK: Conditions

    static func matches(_ condition: DynamoDBPartiQLCondition?, _ item: DynamoDBItem, _ parameters: [DynamoDBValue]) -> Bool {
        guard let condition else { return true }
        func operand(_ operand: DynamoDBPartiQLOperand) -> DynamoDBValue? { evaluate(operand, in: item, parameters) }
        switch condition {
        case .and(let parts):
            return parts.allSatisfy { matches($0, item, parameters) }
        case .or(let parts):
            return parts.contains { matches($0, item, parameters) }
        case .not(let part):
            return !matches(part, item, parameters)
        case .comparison(let left, let comparator, let right):
            guard let first = operand(left), let second = operand(right) else { return comparator == .notEqual && (operand(left) != nil || operand(right) != nil) }
            let order = compare(first, second)
            switch comparator {
            case .equal: return first == second
            case .notEqual: return first != second
            case .less: return order == .orderedAscending
            case .lessOrEqual: return order != .orderedDescending && sameType(first, second)
            case .greater: return order == .orderedDescending
            case .greaterOrEqual: return order != .orderedAscending && sameType(first, second)
            }
        case .in(let left, let values):
            guard let value = operand(left) else { return false }
            return values.contains { operand($0) == value }
        case .between(let value, let low, let high):
            guard let value = operand(value), let low = operand(low), let high = operand(high) else { return false }
            return compare(value, low) != .orderedAscending && compare(value, high) != .orderedDescending && sameType(value, low)
        case .isMissing(let path):
            return operand(path) == nil
        case .isNull(let path):
            return operand(path) == .null
        case .function(let name, let arguments):
            let values = arguments.map(operand)
            switch name {
            case "begins_with":
                guard values.count == 2, case .string(let text)? = values[0], case .string(let prefix)? = values[1] else { return false }
                return text.hasPrefix(prefix)
            case "contains":
                guard values.count == 2, let container = values[0], let wanted = values[1] else { return false }
                switch container {
                case .string(let text): if case .string(let part) = wanted { return text.contains(part) } else { return false }
                case .stringSet(let texts): if case .string(let part) = wanted { return texts.contains(part) } else { return false }
                case .numberSet(let numbers): if case .number(let number) = wanted { return numbers.contains(number) } else { return false }
                case .list(let items): return items.contains(wanted)
                default: return false
                }
            case "attribute_type":
                guard values.count == 2, let value = values[0], case .string(let type)? = values[1] else { return false }
                return value.type.rawValue == type
            case "exists":
                return values.first.map { $0 != nil } ?? false
            default:
                return false
            }
        case .unknown:
            return false
        }
    }

    static func sameType(_ first: DynamoDBValue, _ second: DynamoDBValue) -> Bool { first.type == second.type }

    /// Numbers by value, strings and binary by their bytes; values of different types are unordered (`orderedSame`
    /// only when equal).
    static func compare(_ first: DynamoDBValue?, _ second: DynamoDBValue?) -> ComparisonResult {
        switch (first, second) {
        case (.number(let a)?, .number(let b)?): return a == b ? .orderedSame : a < b ? .orderedAscending : .orderedDescending
        case (.string(let a)?, .string(let b)?): return a == b ? .orderedSame : Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8)) ? .orderedAscending : .orderedDescending
        case (.binary(let a)?, .binary(let b)?): return a == b ? .orderedSame : a.lexicographicallyPrecedes(b) ? .orderedAscending : .orderedDescending
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedAscending
        case (_, nil): return .orderedDescending
        default: return first == second ? .orderedSame : .orderedDescending
        }
    }

    // MARK: Values

    /// An operand's value in an item: a path's, a constant's, a parameter's, and `+`, `-`, `list_append`, `set_add`
    /// and `set_delete` of those.
    static func evaluate(_ operand: DynamoDBPartiQLOperand, in item: DynamoDBItem, _ parameters: [DynamoDBValue]) -> DynamoDBValue? {
        switch operand {
        case .path(let path):
            return value(at: path, in: item)
        case .arithmetic(let sign, let left, let right):
            guard case .number(let first)? = evaluate(left, in: item, parameters), case .number(let second)? = evaluate(right, in: item, parameters),
                  let a = first.decimalValue, let b = second.decimalValue else { return nil }
            return DynamoDBValue.number("\(sign == "-" ? a - b : a + b)")
        case .function(let name, let arguments):
            let values = arguments.map { evaluate($0, in: item, parameters) }
            switch name {
            case "list_append":
                guard values.count == 2, case .list(let first)? = values[0], case .list(let second)? = values[1] else { return nil }
                return .list(first + second)
            case "set_add", "set_delete":
                guard values.count == 2, let base = values[0] ?? values[1], let change = values[1] else { return nil }
                switch (base, change) {
                case (.stringSet(let a), .stringSet(let b)):
                    let result = name == "set_add" ? a + b.filter { !a.contains($0) } : a.filter { !b.contains($0) }
                    return .stringSet(result)
                case (.numberSet(let a), .numberSet(let b)):
                    let result = name == "set_add" ? a + b.filter { !a.contains($0) } : a.filter { !b.contains($0) }
                    return .numberSet(result)
                default:
                    return nil
                }
            default:
                return nil
            }
        default:
            return operand.value(parameters: parameters)
        }
    }

    static func value(at path: DynamoDBAttributePath, in item: DynamoDBItem) -> DynamoDBValue? {
        var current: DynamoDBValue = .map(item)
        for element in path.elements {
            switch (element, current) {
            case (.name(let name), .map(let map)):
                guard let next = map[name] else { return nil }
                current = next
            case (.index(let index), .list(let list)):
                guard list.indices.contains(index) else { return nil }
                current = list[index]
            default:
                return nil
            }
        }
        return current
    }

    /// The item with a top-level attribute (or a map's member under one) set.
    static func setting(_ path: DynamoDBAttributePath, to value: DynamoDBValue, in item: DynamoDBItem) -> DynamoDBItem {
        func set(_ elements: ArraySlice<DynamoDBAttributePath.Element>, in current: DynamoDBValue?) -> DynamoDBValue {
            guard let first = elements.first else { return value }
            switch (first, current) {
            case (.name(let name), .map(let map)?):
                return .map(replacing(name, with: set(elements.dropFirst(), in: map[name]), in: map))
            case (.index(let index), .list(var list)?) where list.indices.contains(index):
                list[index] = set(elements.dropFirst(), in: list[index])
                return .list(list)
            case (.index, .list(var list)?):
                list.append(set(elements.dropFirst(), in: nil))
                return .list(list)
            case (.name(let name), _):
                return .map(DynamoDBItem([DynamoDBAttribute(name: name, value: set(elements.dropFirst(), in: nil))]))
            default:
                return current ?? value
            }
        }
        guard case .map(let result) = set(path.elements[...], in: .map(item)) else { return item }
        return result
    }

    static func removing(_ path: DynamoDBAttributePath, from item: DynamoDBItem) -> DynamoDBItem {
        guard path.isTopLevel else { return item }
        return DynamoDBItem(item.attributes.filter { $0.name != path.attributeName })
    }

    static func replacing(_ name: String, with value: DynamoDBValue, in map: DynamoDBItem) -> DynamoDBItem {
        var attributes = map.attributes
        if let index = attributes.firstIndex(where: { $0.name == name }) {
            attributes[index].value = value
        } else {
            attributes.append(DynamoDBAttribute(name: name, value: value))
        }
        return DynamoDBItem(attributes)
    }

    /// The attributes a SELECT asks for (every one for `*`), in its order.
    static func project(_ item: DynamoDBItem, _ projection: [DynamoDBPartiQLOperand]?, _ parameters: [DynamoDBValue]) -> DynamoDBItem {
        guard let projection else { return item }
        var attributes: [DynamoDBAttribute] = []
        for operand in projection {
            guard let path = operand.path, let value = value(at: path, in: item) else { continue }
            attributes.append(DynamoDBAttribute(name: path.description, value: value))
        }
        return DynamoDBItem(attributes)
    }

    // MARK: JSON

    static func values(_ json: Any?) -> [DynamoDBValue] {
        (json as? [Any] ?? []).compactMap { value in
            guard let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
            return try? DynamoDBJSON.value(from: String(decoding: data, as: UTF8.self))
        }
    }

    static func item(from json: [String: Any]) -> DynamoDBItem? {
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? DynamoDBJSON.item(from: data)
    }

    static func json(_ item: DynamoDBItem) -> [String: Any] {
        SampleDynamoDB.json(Data(DynamoDBJSON.text(item).utf8))
    }
}
#endif
