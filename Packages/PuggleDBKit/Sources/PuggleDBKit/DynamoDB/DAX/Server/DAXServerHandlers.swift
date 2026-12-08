import Foundation

/// What a `DAXServer` does with each method: reads its arguments, asks DynamoDB, and writes the reply's values as a
/// DAX node does (after the empty array the connection has already written).
///
/// A projection is applied here, not by DynamoDB: the item is read whole and each projected path's value is picked out
/// of it, so a list position (`Tags[1]`) is answered at its own place, as DAX answers it.
struct DAXServerHandlers {
    let server: DAXServer
    let node: DAXEndpoint
    /// Where the connection's items are read and written.
    let backend: DynamoDBClient
    /// Whose tables they are: key schemas are kept apart by it.
    let scope: String

    /// How many arguments each method takes after its number.
    static func argumentCount(_ method: DAXMethod) -> Int {
        switch method {
        case .authorizeConnection: 5
        case .defineAttributeList, .defineAttributeListId, .defineKeySchema: 1
        case .endpoints: 0
        case .getItem, .deleteItem, .updateItem, .query: 3
        case .putItem, .transactGetItems: 4
        case .scan, .batchGetItem, .batchWriteItem: 2
        case .transactWriteItems: 9
        }
    }

    func handle(_ method: DAXMethod, _ arguments: [DAXCBORItem], into writer: inout DAXCBORWriter) async throws {
        switch method {
        case .authorizeConnection:
            break
        case .endpoints:
            writeEndpoints(await server.currentNodes(), into: &writer)
        case .defineKeySchema:
            let schema = try await keySchema(arguments[0])
            writer.mapHeader(schema.names.count)
            writer.text(schema.partition.name)
            writer.text(schema.partition.type.rawValue)
            if let sort = schema.sort {
                writer.text(sort.name)
                writer.text(sort.type.rawValue)
            }
        case .defineAttributeListId:
            guard let names = arguments[0].array?.compactMap(\.text) else { throw Self.invalid("An attribute list must be a list of names.") }
            writer.int(server.listID(names))
        case .defineAttributeList:
            guard let id = arguments[0].int, let names = server.names(id) else { throw Self.invalid("Unknown attribute list ID.") }
            writer.arrayHeader(names.count)
            for name in names { writer.text(name) }
        case .getItem:
            try await getItem(arguments, into: &writer)
        case .putItem, .updateItem, .deleteItem:
            try await writeItem(method, arguments, into: &writer)
        case .query, .scan:
            try await page(method, arguments, into: &writer)
        case .batchGetItem:
            try await batchGetItem(arguments, into: &writer)
        case .batchWriteItem:
            try await batchWriteItem(arguments, into: &writer)
        case .transactGetItems:
            try await transactGetItems(arguments, into: &writer)
        case .transactWriteItems:
            try await transactWriteItems(arguments, into: &writer)
        }
    }

    // MARK: Metadata

    private func writeEndpoints(_ nodes: [DAXEndpoint], into writer: inout DAXCBORWriter) {
        writer.arrayHeader(nodes.count)
        for (index, endpoint) in nodes.enumerated() {
            writer.mapHeader(7)
            writer.int(0)
            writer.int(endpoint.nodeID ?? index)
            writer.int(1)
            writer.text(endpoint.hostname ?? endpoint.address)
            writer.int(2)
            writer.byteString(Self.addressBytes(endpoint.address))
            writer.int(3)
            writer.int(endpoint.port)
            writer.int(4)
            writer.int(endpoint.role == .leader ? 1 : 2)
            writer.int(5)
            writer.text(endpoint.availabilityZone ?? "")
            writer.int(6)
            writer.int(endpoint.leaderSessionID ?? 1)
        }
    }

    /// An IPv4 address's 4 bytes or an IPv6 address's 16; 127.0.0.1 for a name.
    static func addressBytes(_ text: String) -> [UInt8] {
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 { return withUnsafeBytes(of: &v4) { Array($0) } }
        var v6 = in6_addr()
        let bare = text.hasPrefix("[") && text.hasSuffix("]") ? String(text.dropFirst().dropLast()) : text
        if inet_pton(AF_INET6, bare, &v6) == 1 { return withUnsafeBytes(of: &v6) { Array($0) } }
        return [127, 0, 0, 1]
    }

    // MARK: Single items

    private func getItem(_ arguments: [DAXCBORItem], into writer: inout DAXCBORWriter) async throws {
        let table = try Self.tableName(arguments[0])
        let schema = try await keySchema(arguments[0])
        let key = try DAXKeys.decode(try Self.bytes(arguments[1], "key"), schema: schema)
        let options = Self.options(arguments[2])
        let paths = try options[DAXParameter.projectionExpression.rawValue].map { try DAXExpressionDecompiler.projection(try Self.bytes($0, "projection")).paths }
        let reply = try await call(table) {
            try await backend.getItem(DynamoDBGetItemRequest(tableName: table, key: key, consistentRead: Self.flag(options[DAXParameter.consistentRead.rawValue]),
                                                             returnConsumedCapacity: Self.capacity(options[DAXParameter.returnConsumedCapacity.rawValue])))
        }
        writer.indefiniteMapStart()
        if let item = reply.item {
            writer.int(0)
            writeItem(item, schema: schema, paths: paths, into: &writer)
        }
        if let capacity = reply.consumedCapacity {
            writer.int(1)
            Self.writeCapacity(capacity, into: &writer)
        }
        writer.end()
    }

    private func writeItem(_ method: DAXMethod, _ arguments: [DAXCBORItem], into writer: inout DAXCBORWriter) async throws {
        let table = try Self.tableName(arguments[0])
        let schema = try await keySchema(arguments[0])
        let key = try DAXKeys.decode(try Self.bytes(arguments[1], "key"), schema: schema)
        let options = Self.options(arguments[method == .putItem ? 3 : 2])
        let condition = try options[DAXParameter.conditionExpression.rawValue].map { try DAXExpressionDecompiler.condition(try Self.bytes($0, "condition")) }
        let update = try options[DAXParameter.updateExpression.rawValue].map { try DAXExpressionDecompiler.update(try Self.bytes($0, "update")) }
        let texts = DynamoDBExpressions(condition: condition, update: update).written()
        let returnValues = Self.returnValues(options[DAXParameter.returnValues.rawValue])
        let writeOptions = DynamoDBWriteOptions(conditionExpression: texts.condition, expressionAttributes: texts.attributes, returnValues: returnValues,
                                                returnConsumedCapacity: Self.capacity(options[DAXParameter.returnConsumedCapacity.rawValue]),
                                                returnItemCollectionMetrics: Self.metrics(options[DAXParameter.returnItemCollectionMetrics.rawValue]))
        let reply: DynamoDBWriteItemReply
        switch method {
        case .putItem:
            let item = try self.item(key: key, values: try Self.bytes(arguments[2], "values"))
            reply = try await call(table) { try await backend.putItem(DynamoDBPutItemRequest(tableName: table, item: item, options: writeOptions)) }
        case .updateItem:
            reply = try await call(table) {
                try await backend.updateItem(DynamoDBUpdateItemRequest(tableName: table, key: key, updateExpression: texts.update, options: writeOptions))
            }
        default:
            reply = try await call(table) { try await backend.deleteItem(DynamoDBDeleteItemRequest(tableName: table, key: key, options: writeOptions)) }
        }
        writer.indefiniteMapStart()
        if let attributes = reply.attributes {
            writer.int(2)
            switch returnValues {
            case .updatedOld?, .updatedNew?:
                let names = DAXKeys.nonKeyNames(of: attributes, schema: schema)
                var inner = DAXCBORWriter()
                inner.int(server.listID(names))
                inner.mapHeader(names.count)
                for (index, name) in names.enumerated() {
                    inner.int(index)
                    if let value = attributes[name] { DAXAttributeValues.write(value, to: &inner) } else { inner.null() }
                }
                writer.byteString(inner.bytes)
            default:
                writer.byteString(valueBytes(attributes, schema: schema))
            }
        }
        if let capacity = reply.consumedCapacity {
            writer.int(1)
            Self.writeCapacity(capacity, into: &writer)
        }
        if let metrics = reply.itemCollectionMetrics {
            writer.int(3)
            writer.byteString(Self.metricsBytes(metrics))
        }
        writer.end()
    }

    // MARK: Pages

    private func page(_ method: DAXMethod, _ arguments: [DAXCBORItem], into writer: inout DAXCBORWriter) async throws {
        let table = try Self.tableName(arguments[0])
        let schema = try await keySchema(arguments[0])
        let options = Self.options(arguments[method == .query ? 2 : 1])
        let paths = try options[DAXParameter.projectionExpression.rawValue].map { try DAXExpressionDecompiler.projection(try Self.bytes($0, "projection")).paths }
        let filter = try options[DAXParameter.filterExpression.rawValue].map { try DAXExpressionDecompiler.condition(try Self.bytes($0, "filter")) }
        var keyCondition: DynamoDBCondition?
        if method == .query {
            guard !arguments[1].isNull else { throw Self.invalid("Either the KeyConditions or KeyConditionExpression parameter must be specified in the request.") }
            keyCondition = try DAXExpressionDecompiler.condition(try Self.bytes(arguments[1], "key condition"))
        }
        let texts = DynamoDBExpressions(keyCondition: keyCondition, filter: filter).written()
        let indexName = options[DAXParameter.indexName.rawValue].flatMap { $0.bytes.flatMap { String(bytes: $0, encoding: .utf8) } ?? $0.text }
        var startKey: DynamoDBItem?
        if let start = options[DAXParameter.exclusiveStartKey.rawValue], !start.isNull {
            let bytes = try Self.bytes(start, "exclusive start key")
            startKey = indexName != nil ? try DAXKeys.decodeCompound(bytes) : try DAXKeys.decode(bytes, schema: schema)
        }
        var select = Self.select(options[DAXParameter.select.rawValue])
        // The projection is applied here, so DynamoDB is asked for whole items.
        if select == .specificAttributes { select = nil }
        let readOptions = DynamoDBReadOptions(indexName: indexName, filterExpression: texts.filter, expressionAttributes: texts.attributes, select: select,
                                              limit: options[DAXParameter.limit.rawValue]?.int, consistentRead: Self.flag(options[DAXParameter.consistentRead.rawValue]),
                                              exclusiveStartKey: startKey,
                                              returnConsumedCapacity: Self.capacity(options[DAXParameter.returnConsumedCapacity.rawValue]))
        let page: DynamoDBItemPage
        if method == .query {
            let forward: Bool? = options[DAXParameter.scanIndexForward.rawValue].map { $0.int.map { $0 != 0 } ?? ($0 != .bool(false)) }
            page = try await call(table) {
                try await backend.query(DynamoDBQueryRequest(tableName: table, keyConditionExpression: texts.keyCondition ?? "", scanIndexForward: forward,
                                                             options: readOptions))
            }
        } else {
            page = try await call(table) {
                try await backend.scan(DynamoDBScanRequest(tableName: table, segment: options[DAXParameter.segment.rawValue]?.int,
                                                           totalSegments: options[DAXParameter.totalSegments.rawValue]?.int, options: readOptions))
            }
        }
        writer.indefiniteMapStart()
        if select != .count {
            writer.int(7)
            writer.arrayHeader(page.items.count)
            for item in page.items {
                if let paths {
                    Self.writeProjected(item, paths: paths, into: &writer)
                } else {
                    writer.arrayHeader(2)
                    writer.byteString(try keyBytes(item, schema: schema))
                    writer.byteString(valueBytes(item, schema: schema))
                }
            }
        }
        writer.int(8)
        writer.int(page.count)
        writer.int(10)
        writer.int(page.scannedCount)
        if let last = page.lastEvaluatedKey {
            writer.int(9)
            writer.byteString(indexName != nil ? DAXKeys.encodeCompound(last) : try keyBytes(last, schema: schema))
        }
        if let capacity = page.consumedCapacity {
            writer.int(1)
            Self.writeCapacity(capacity, into: &writer)
        }
        writer.end()
    }

    // MARK: Batches

    private func batchGetItem(_ arguments: [DAXCBORItem], into writer: inout DAXCBORWriter) async throws {
        guard let entries = arguments[0].map else { throw Self.invalid("The request items must be a map of tables.") }
        var requestItems: [String: DynamoDBKeysAndAttributes] = [:]
        var schemas: [String: DAXKeySchema] = [:]
        var paths: [String: [DynamoDBAttributePath]] = [:]
        var order: [String] = []
        for entry in entries {
            let table = try Self.tableName(entry.key)
            guard let parts = entry.value.array, parts.count == 3 else { throw Self.invalid("Each table's request must be [consistent read, projection, keys].") }
            let schema = try await keySchema(entry.key)
            schemas[table] = schema
            if !parts[1].isNull { paths[table] = try DAXExpressionDecompiler.projection(try Self.bytes(parts[1], "projection")).paths }
            var keys: [DynamoDBItem] = []
            for key in parts[2].array ?? [] { keys.append(try DAXKeys.decode(try Self.bytes(key, "key"), schema: schema)) }
            requestItems[table] = DynamoDBKeysAndAttributes(keys: keys, consistentRead: Self.flag(parts[0]))
            order.append(table)
        }
        let options = Self.options(arguments[1])
        let reply = try await call(nil) {
            try await backend.batchGetItem(DynamoDBBatchGetItemRequest(requestItems: requestItems,
                                                                       returnConsumedCapacity: Self.capacity(options[DAXParameter.returnConsumedCapacity.rawValue])))
        }
        writer.arrayHeader(2)
        let answered = order.filter { reply.responses[$0] != nil }
        writer.mapHeader(answered.count)
        for table in answered {
            guard let schema = schemas[table] else { continue }
            let items = reply.responses[table] ?? []
            writer.text(table)
            if let projected = paths[table] {
                writer.arrayHeader(items.count)
                for item in items { Self.writeProjected(item, paths: projected, into: &writer) }
            } else {
                writer.arrayHeader(items.count * 2)
                for item in items {
                    writer.byteString(try keyBytes(item, schema: schema))
                    writer.byteString(valueBytes(item, schema: schema))
                }
            }
        }
        let unprocessed = order.filter { !(reply.unprocessedKeys[$0]?.keys.isEmpty ?? true) }
        writer.mapHeader(unprocessed.count)
        for table in unprocessed {
            guard let schema = schemas[table], let keys = reply.unprocessedKeys[table]?.keys else { continue }
            writer.text(table)
            writer.arrayHeader(keys.count)
            for key in keys { writer.byteString(try keyBytes(key, schema: schema)) }
        }
        writer.arrayHeader(reply.consumedCapacity.count)
        for capacity in reply.consumedCapacity { Self.writeCapacity(capacity, into: &writer) }
    }

    private func batchWriteItem(_ arguments: [DAXCBORItem], into writer: inout DAXCBORWriter) async throws {
        guard let entries = arguments[0].map else { throw Self.invalid("The request items must be a map of tables.") }
        var requestItems: [String: [DynamoDBWriteRequest]] = [:]
        var schemas: [String: DAXKeySchema] = [:]
        for entry in entries {
            let table = try Self.tableName(entry.key)
            let schema = try await keySchema(entry.key)
            schemas[table] = schema
            let parts = entry.value.array ?? []
            guard parts.count % 2 == 0 else { throw Self.invalid("Each write must be a key and its values, or a key and null.") }
            var writes: [DynamoDBWriteRequest] = []
            for index in stride(from: 0, to: parts.count, by: 2) {
                let key = try DAXKeys.decode(try Self.bytes(parts[index], "key"), schema: schema)
                if parts[index + 1].isNull {
                    writes.append(.delete(key: key))
                } else {
                    writes.append(.put(item: try item(key: key, values: try Self.bytes(parts[index + 1], "values"))))
                }
            }
            requestItems[table] = writes
        }
        let options = Self.options(arguments[1])
        let reply = try await call(nil) {
            try await backend.batchWriteItem(DynamoDBBatchWriteItemRequest(
                requestItems: requestItems, returnConsumedCapacity: Self.capacity(options[DAXParameter.returnConsumedCapacity.rawValue]),
                returnItemCollectionMetrics: Self.metrics(options[DAXParameter.returnItemCollectionMetrics.rawValue])))
        }
        let unprocessed = reply.unprocessedItems.filter { !$0.value.isEmpty }
        if unprocessed.isEmpty {
            writer.null()
        } else {
            writer.mapHeader(unprocessed.count)
            for (table, writes) in unprocessed.sorted(by: { $0.key < $1.key }) {
                guard let schema = schemas[table] else { continue }
                writer.text(table)
                writer.arrayHeader(writes.count * 2)
                for write in writes {
                    switch write {
                    case .put(let item):
                        writer.byteString(try keyBytes(item, schema: schema))
                        writer.byteString(valueBytes(item, schema: schema))
                    case .delete(let key):
                        writer.byteString(try keyBytes(key, schema: schema))
                        writer.null()
                    }
                }
            }
        }
        writer.arrayHeader(reply.consumedCapacity.count)
        for capacity in reply.consumedCapacity { Self.writeCapacity(capacity, into: &writer) }
        Self.writeMetricsByTable(reply.itemCollectionMetrics, into: &writer)
    }

    // MARK: Transactions

    private func transactGetItems(_ arguments: [DAXCBORItem], into writer: inout DAXCBORWriter) async throws {
        let tables = arguments[0].array ?? []
        let keys = arguments[1].array ?? []
        let projections = arguments[2].array ?? []
        guard tables.count == keys.count, projections.count == tables.count else { throw Self.invalid("Each get needs its table, key and projection.") }
        var gets: [DynamoDBTransactGet] = []
        var schemas: [DAXKeySchema] = []
        var paths: [[DynamoDBAttributePath]?] = []
        for index in tables.indices {
            let schema = try await keySchema(tables[index])
            schemas.append(schema)
            gets.append(DynamoDBTransactGet(tableName: try Self.tableName(tables[index]),
                                            key: try DAXKeys.decode(try Self.bytes(keys[index], "key"), schema: schema)))
            paths.append(projections[index].isNull ? nil : try DAXExpressionDecompiler.projection(try Self.bytes(projections[index], "projection")).paths)
        }
        let options = Self.options(arguments[3])
        let reply = try await call(nil) {
            try await backend.transactGetItems(DynamoDBTransactGetItemsRequest(
                transactItems: gets, returnConsumedCapacity: Self.capacity(options[DAXParameter.returnConsumedCapacity.rawValue])))
        }
        writer.arrayHeader(2)
        writer.arrayHeader(gets.count)
        for index in gets.indices {
            if index < reply.items.count, let item = reply.items[index] {
                writeItem(item, schema: schemas[index], paths: paths[index], into: &writer)
            } else {
                writer.null()
            }
        }
        Self.writeExtendedCapacities(reply.consumedCapacity, into: &writer)
    }

    private func transactWriteItems(_ arguments: [DAXCBORItem], into writer: inout DAXCBORWriter) async throws {
        let operations = arguments[0].array ?? []
        let tables = arguments[1].array ?? []
        let keys = arguments[2].array ?? []
        let values = arguments[3].array ?? []
        let returns = arguments[5].array ?? []
        let conditions = arguments[6].array ?? []
        let updates = arguments[7].array ?? []
        let count = operations.count
        guard [tables, keys, values, returns, conditions, updates].allSatisfy({ $0.count == count }) else {
            throw Self.invalid("Each action needs its operation, table, key, values, return setting, condition and update.")
        }
        var actions: [DynamoDBTransactWrite] = []
        var schemas: [DAXKeySchema] = []
        for index in 0..<count {
            let table = try Self.tableName(tables[index])
            let schema = try await keySchema(tables[index])
            schemas.append(schema)
            let key = try DAXKeys.decode(try Self.bytes(keys[index], "key"), schema: schema)
            let condition = conditions[index].isNull ? nil : try DAXExpressionDecompiler.condition(try Self.bytes(conditions[index], "condition"))
            let update = updates[index].isNull ? nil : try DAXExpressionDecompiler.update(try Self.bytes(updates[index], "update"))
            let texts = DynamoDBExpressions(condition: condition, update: update).written()
            let returnsOld = returns[index].int == 2
            switch operations[index].int {
            case DAXCodes.TransactOperation.put.rawValue?:
                let item = try item(key: key, values: try Self.bytes(values[index], "values"))
                actions.append(.put(tableName: table, item: item, conditionExpression: texts.condition, expressionAttributes: texts.attributes,
                                    returnsItemOnConditionFailure: returnsOld))
            case DAXCodes.TransactOperation.delete.rawValue?:
                actions.append(.delete(tableName: table, key: key, conditionExpression: texts.condition, expressionAttributes: texts.attributes,
                                       returnsItemOnConditionFailure: returnsOld))
            case DAXCodes.TransactOperation.partialUpdate.rawValue?:
                guard let updateText = texts.update else { throw Self.invalid("An update action needs its update expression.") }
                actions.append(.update(tableName: table, key: key, updateExpression: updateText, conditionExpression: texts.condition,
                                       expressionAttributes: texts.attributes, returnsItemOnConditionFailure: returnsOld))
            case DAXCodes.TransactOperation.check.rawValue?:
                guard let conditionText = texts.condition else { throw Self.invalid("A condition check needs its condition expression.") }
                actions.append(.conditionCheck(tableName: table, key: key, conditionExpression: conditionText, expressionAttributes: texts.attributes,
                                               returnsItemOnConditionFailure: returnsOld))
            default:
                throw Self.invalid("Unknown transaction operation.")
            }
        }
        let options = Self.options(arguments[8])
        let token = options[DAXParameter.clientRequestToken.rawValue]?.text
        let reply: DynamoDBTransactWriteItemsReply
        do {
            reply = try await backend.transactWriteItems(DynamoDBTransactWriteItemsRequest(
                transactItems: actions, clientRequestToken: token,
                returnConsumedCapacity: Self.capacity(options[DAXParameter.returnConsumedCapacity.rawValue]),
                returnItemCollectionMetrics: Self.metrics(options[DAXParameter.returnItemCollectionMetrics.rawValue])))
        } catch let error as DynamoDBError where !error.cancellationReasons.isEmpty {
            let reasons = error.cancellationReasons.enumerated().map { index, reason in
                DAXServerError.Reason(code: reason.code, message: reason.message,
                                      item: reason.item.flatMap { item in index < schemas.count ? valueBytes(item, schema: schemas[index]) : nil })
            }
            throw DAXServer.serverError(error, reasons: reasons)
        }
        writer.arrayHeader(3)
        writer.arrayHeader(0)
        Self.writeExtendedCapacities(reply.consumedCapacity, into: &writer)
        Self.writeMetricsByTable(reply.itemCollectionMetrics, into: &writer)
    }

    // MARK: Keys, items and values

    /// The table's key schema; a missing table is DAX's ResourceNotFound.
    private func keySchema(_ table: DAXCBORItem) async throws -> DAXKeySchema {
        let name = try Self.tableName(table)
        do {
            return try await server.keySchema(name, scope: scope, backend: backend)
        } catch let error as DynamoDBError where error.isNotFound {
            server.forgetKeySchema(name, scope: scope)
            throw DAXServer.serverError(error)
        }
    }

    /// Runs a DynamoDB request, forgetting the table's key schema when DynamoDB says the table is gone.
    private func call<Reply>(_ table: String?, _ body: () async throws -> Reply) async throws -> Reply {
        do {
            return try await body()
        } catch let error as DynamoDBError where error.isNotFound {
            if let table { server.forgetKeySchema(table, scope: scope) }
            throw error
        }
    }

    /// An item from its key and its other attributes' bytes (a list's number and its values).
    private func item(key: DynamoDBItem, values bytes: [UInt8]) throws -> DynamoDBItem {
        let decoded = try DAXKeys.decodeValues(bytes)
        guard let names = server.names(decoded.listID) else { throw Self.invalid("Unknown attribute list ID \(decoded.listID).") }
        guard names.count == decoded.values.count else { throw Self.invalid("The attribute list has \(names.count) names for \(decoded.values.count) values.") }
        var attributes = key.attributes
        for (name, value) in zip(names, decoded.values) { attributes.append(DynamoDBAttribute(name: name, value: value)) }
        return DynamoDBItem(attributes)
    }

    private func keyBytes(_ item: DynamoDBItem, schema: DAXKeySchema) throws -> [UInt8] {
        try DAXKeys.encode(item.only(schema.names), schema: schema)
    }

    /// The bytes of an item's attributes besides the key, under their list's number.
    private func valueBytes(_ item: DynamoDBItem, schema: DAXKeySchema) -> [UInt8] {
        let names = DAXKeys.nonKeyNames(of: item, schema: schema)
        return DAXKeys.encodeValues(item, names: names, listID: server.listID(names))
    }

    /// An item reply: its projected values, or its attributes' bytes.
    private func writeItem(_ item: DynamoDBItem, schema: DAXKeySchema, paths: [DynamoDBAttributePath]?, into writer: inout DAXCBORWriter) {
        if let paths {
            Self.writeProjected(item, paths: paths, into: &writer)
        } else {
            writer.byteString(valueBytes(item, schema: schema))
        }
    }

    /// `{ordinal: value}` for each projected path the item has.
    static func writeProjected(_ item: DynamoDBItem, paths: [DynamoDBAttributePath], into writer: inout DAXCBORWriter) {
        let found = paths.enumerated().compactMap { index, path in value(at: path, in: item).map { (index, $0) } }
        writer.mapHeader(found.count)
        for (index, value) in found {
            writer.int(index)
            DAXAttributeValues.write(value, to: &writer)
        }
    }

    /// The value at a path in an item: through maps by name and lists by position.
    static func value(at path: DynamoDBAttributePath, in item: DynamoDBItem) -> DynamoDBValue? {
        var current: DynamoDBValue?
        for (offset, element) in path.elements.enumerated() {
            switch element {
            case .name(let name):
                if offset == 0 {
                    current = item[name]
                } else if case .map(let map)? = current {
                    current = map[name]
                } else {
                    return nil
                }
            case .index(let position):
                guard case .list(let list)? = current, list.indices.contains(position) else { return nil }
                current = list[position]
            }
            if current == nil { return nil }
        }
        return current
    }

    // MARK: Capacity and item collections

    /// A request's capacity as a byte string: the table, the units, the table's units, then the global and local
    /// secondary indexes' units.
    static func writeCapacity(_ capacity: DynamoDBConsumedCapacity, into writer: inout DAXCBORWriter) {
        var inner = DAXCBORWriter()
        inner.text(capacity.tableName)
        inner.double(capacity.total.capacityUnits ?? 0)
        if let table = capacity.table?.capacityUnits { inner.double(table) } else { inner.null() }
        for indexes in [capacity.globalSecondaryIndexes, capacity.localSecondaryIndexes] {
            if indexes.isEmpty {
                inner.null()
                continue
            }
            inner.mapHeader(indexes.count)
            for (name, units) in indexes.sorted(by: { $0.key < $1.key }) {
                inner.text(name)
                inner.double(units.capacityUnits ?? 0)
            }
        }
        writer.byteString(inner.bytes)
    }

    /// A transaction's capacities: a map for each table.
    static func writeExtendedCapacities(_ capacities: [DynamoDBConsumedCapacity], into writer: inout DAXCBORWriter) {
        func units(_ capacity: DynamoDBCapacity, into writer: inout DAXCBORWriter) {
            writer.indefiniteMapStart()
            if let total = capacity.capacityUnits {
                writer.int(1)
                writer.double(total)
            }
            if let read = capacity.readCapacityUnits {
                writer.int(2)
                writer.double(read)
            }
            if let write = capacity.writeCapacityUnits {
                writer.int(3)
                writer.double(write)
            }
            writer.end()
        }
        writer.arrayHeader(capacities.count)
        for capacity in capacities {
            writer.indefiniteMapStart()
            if let total = capacity.total.capacityUnits {
                writer.int(1)
                writer.double(total)
            }
            if let read = capacity.total.readCapacityUnits {
                writer.int(2)
                writer.double(read)
            }
            if let write = capacity.total.writeCapacityUnits {
                writer.int(3)
                writer.double(write)
            }
            writer.int(4)
            writer.text(capacity.tableName)
            if let table = capacity.table {
                writer.int(5)
                units(table, into: &writer)
            }
            for (key, indexes) in [(6, capacity.globalSecondaryIndexes), (7, capacity.localSecondaryIndexes)] where !indexes.isEmpty {
                writer.int(key)
                writer.mapHeader(indexes.count)
                for (name, share) in indexes.sorted(by: { $0.key < $1.key }) {
                    writer.text(name)
                    units(share, into: &writer)
                }
            }
            writer.end()
        }
    }

    /// An item collection's size: the partition key's value, then the low and high estimates in GB.
    static func metricsBytes(_ metrics: DynamoDBItemCollectionMetrics) -> [UInt8] {
        var inner = DAXCBORWriter()
        if let key = metrics.itemCollectionKey.attributes.first?.value {
            DAXAttributeValues.write(key, to: &inner)
        } else {
            inner.null()
        }
        for estimate in metrics.sizeEstimateRangeGB.prefix(2) { inner.double(estimate) }
        return inner.bytes
    }

    /// Item collection sizes by table.
    static func writeMetricsByTable(_ metrics: [String: [DynamoDBItemCollectionMetrics]], into writer: inout DAXCBORWriter) {
        writer.mapHeader(metrics.count)
        for (table, sizes) in metrics.sorted(by: { $0.key < $1.key }) {
            writer.text(table)
            writer.arrayHeader(sizes.count)
            for size in sizes { writer.byteString(metricsBytes(size)) }
        }
    }

    // MARK: Arguments

    static func tableName(_ item: DAXCBORItem) throws -> String {
        if let bytes = item.bytes, let name = String(bytes: bytes, encoding: .utf8), !name.isEmpty { return name }
        if let name = item.text, !name.isEmpty { return name }
        throw invalid("The table name must be a non-empty string.")
    }

    static func bytes(_ item: DAXCBORItem, _ what: String) throws -> [UInt8] {
        guard let bytes = item.bytes else { throw invalid("The \(what) must be a byte string.") }
        return bytes
    }

    /// The optional parameters, by number: null, a map or an indefinite map.
    static func options(_ item: DAXCBORItem) -> [Int: DAXCBORItem] {
        var result: [Int: DAXCBORItem] = [:]
        for pair in item.map ?? [] {
            if let key = pair.key.int, !pair.value.isNull { result[key] = pair.value }
        }
        return result
    }

    /// A flag sent as a Boolean or a number.
    static func flag(_ item: DAXCBORItem?) -> Bool? {
        switch item {
        case .bool(let flag)?: flag
        case let item?: item.int.map { $0 != 0 }
        case nil: nil
        }
    }

    static func capacity(_ item: DAXCBORItem?) -> DynamoDBReturnConsumedCapacity? {
        switch item?.int {
        case 1?: .total
        case 2?: .indexes
        default: nil
        }
    }

    static func metrics(_ item: DAXCBORItem?) -> DynamoDBReturnItemCollectionMetrics? {
        item?.int == 1 ? .size : nil
    }

    static func returnValues(_ item: DAXCBORItem?) -> DynamoDBReturnValues? {
        switch item?.int {
        case 2?: .allOld
        case 3?: .updatedOld
        case 4?: .allNew
        case 5?: .updatedNew
        default: nil
        }
    }

    static func select(_ item: DAXCBORItem?) -> DynamoDBSelect? {
        switch item?.int {
        case 2?: .allProjectedAttributes
        case 3?: .count
        case 4?: .specificAttributes
        default: nil
        }
    }

    static func invalid(_ message: String) -> DAXServerError {
        DAXServerError(codes: [4, 37, 38, 39, 46], message: message, errorCode: "ValidationException", status: 400)
    }
}
