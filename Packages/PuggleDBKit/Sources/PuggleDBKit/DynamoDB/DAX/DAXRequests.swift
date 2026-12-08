import Foundation

/// A request ready for one node: the method, its arguments as written for that node (attribute list numbers are the
/// node's own), and how to read its reply.
struct DAXPreparedRequest<Reply: Sendable>: Sendable {
    var method: DAXMethod
    var arguments: [UInt8]
    /// Reads the reply's values.
    var read: @Sendable ([DAXCBORItem], any DAXLookups) async throws -> Reply
    /// Reads a cancelled transaction's reasons, putting back each action's key.
    var reasons: (@Sendable ([DAXServerError.Reason], any DAXLookups) async throws -> [DynamoDBCancellationReason])?
}

/// A request's expressions compiled for DAX, after they were read and checked as DynamoDB reads and checks them.
struct DAXCompiledExpressions: Sendable {
    var keyCondition: [UInt8]?
    var filter: [UInt8]?
    var condition: [UInt8]?
    var update: [UInt8]?
    var projection: [UInt8]?
    /// The projection's paths, in order, for rebuilding projected items.
    var projectionPaths: [DynamoDBAttributePath]?

    /// Reads, checks and compiles. Throws a `ValidationException` in DynamoDB's words.
    static func compile(_ texts: DynamoDBExpressionTexts, operation: String) throws(DynamoDBError) -> DAXCompiledExpressions {
        let trees: DynamoDBExpressions
        do {
            trees = try DynamoDBExpressions.parse(texts)
        } catch {
            throw DynamoDBError(code: "ValidationException", message: error.description, status: 400, service: .daxManagement, operation: operation)
        }
        return DAXCompiledExpressions(
            keyCondition: trees.keyCondition.map(DAXExpressionCompiler.compile), filter: trees.filter.map(DAXExpressionCompiler.compile),
            condition: trees.condition.map(DAXExpressionCompiler.compile), update: trees.update.map(DAXExpressionCompiler.compile),
            projection: trees.projection.map(DAXExpressionCompiler.compile), projectionPaths: trees.projection?.paths
        )
    }
}

/// Writes the ten item requests as DAX takes them, and reads their replies.
///
/// Every request names its table in a byte string (a batch's map names them in text), gives keys as key bytes and
/// items' other attributes as an attribute list's number and values, and ends with its optional parameters (a map, or
/// null when there are none). A reply is null or a map keyed by number: 0 the item, 1 capacity, 2 the attributes a
/// write returns, 3 its item collection's size, 7 a page's items, 8 their count, 9 the last key, 10 the count scanned.
enum DAXRequests {
    // MARK: Single items

    static func getItem(_ request: DynamoDBGetItemRequest, on lookups: any DAXLookups) async throws -> DAXPreparedRequest<DynamoDBGetItemReply> {
        let operation = DAXMethod.getItem.operation
        let expressions = try DAXCompiledExpressions.compile(
            DynamoDBExpressionTexts(projection: request.projectionExpression, names: request.expressionAttributeNames), operation: operation)
        let schema = try await lookups.keySchema(request.tableName)
        let key = try keyBytes(request.key, schema: schema, operation: operation)
        var writer = DAXCBORWriter()
        writer.byteString(Array(request.tableName.utf8))
        writer.byteString(key)
        var parameters = DAXParameters()
        parameters.set(.projectionExpression, bytes: expressions.projection)
        parameters.set(.consistentRead, bool: request.consistentRead == true ? true : nil)
        parameters.set(.returnConsumedCapacity, int: DAXCodes.returnConsumedCapacity(request.returnConsumedCapacity))
        parameters.write(to: &writer)
        let requestKey = request.key
        let paths = expressions.projectionPaths
        return DAXPreparedRequest(method: .getItem, arguments: writer.bytes, read: { values, lookups in
            guard let reply = values.first, !reply.isNull else { return DynamoDBGetItemReply(item: nil) }
            let item = try await readItem(reply.member(0), key: requestKey, paths: paths, lookups: lookups)
            return DynamoDBGetItemReply(item: item, consumedCapacity: try DAXReplies.simpleCapacity(reply.member(1) ?? .null))
        })
    }

    static func putItem(_ request: DynamoDBPutItemRequest, on lookups: any DAXLookups) async throws -> DAXPreparedRequest<DynamoDBWriteItemReply> {
        let operation = DAXMethod.putItem.operation
        let options = request.options
        let expressions = try DAXCompiledExpressions.compile(
            DynamoDBExpressionTexts(condition: options.conditionExpression, attributes: options.expressionAttributes), operation: operation)
        let schema = try await lookups.keySchema(request.tableName)
        let key = try keyBytes(ofItem: request.item, schema: schema, operation: operation)
        let values = try await valueBytes(request.item, schema: schema, lookups: lookups)
        var writer = DAXCBORWriter()
        writer.byteString(Array(request.tableName.utf8))
        writer.byteString(key)
        writer.byteString(values)
        var parameters = DAXParameters()
        parameters.set(.conditionExpression, bytes: expressions.condition)
        writeOptions(options, to: &parameters)
        parameters.write(to: &writer)
        return DAXPreparedRequest(method: .putItem, arguments: writer.bytes, read: writeReader(key: request.item.only(schema.names), schema: schema,
                                                                                                returnValues: options.returnValues))
    }

    static func updateItem(_ request: DynamoDBUpdateItemRequest, on lookups: any DAXLookups) async throws -> DAXPreparedRequest<DynamoDBWriteItemReply> {
        let operation = DAXMethod.updateItem.operation
        let options = request.options
        let expressions = try DAXCompiledExpressions.compile(
            DynamoDBExpressionTexts(condition: options.conditionExpression, update: request.updateExpression, attributes: options.expressionAttributes),
            operation: operation)
        let schema = try await lookups.keySchema(request.tableName)
        let key = try keyBytes(request.key, schema: schema, operation: operation)
        var writer = DAXCBORWriter()
        writer.byteString(Array(request.tableName.utf8))
        writer.byteString(key)
        var parameters = DAXParameters()
        parameters.set(.updateExpression, bytes: expressions.update)
        parameters.set(.conditionExpression, bytes: expressions.condition)
        writeOptions(options, to: &parameters)
        parameters.write(to: &writer)
        return DAXPreparedRequest(method: .updateItem, arguments: writer.bytes, read: writeReader(key: request.key, schema: schema,
                                                                                                   returnValues: options.returnValues))
    }

    static func deleteItem(_ request: DynamoDBDeleteItemRequest, on lookups: any DAXLookups) async throws -> DAXPreparedRequest<DynamoDBWriteItemReply> {
        let operation = DAXMethod.deleteItem.operation
        let options = request.options
        let expressions = try DAXCompiledExpressions.compile(
            DynamoDBExpressionTexts(condition: options.conditionExpression, attributes: options.expressionAttributes), operation: operation)
        let schema = try await lookups.keySchema(request.tableName)
        let key = try keyBytes(request.key, schema: schema, operation: operation)
        var writer = DAXCBORWriter()
        writer.byteString(Array(request.tableName.utf8))
        writer.byteString(key)
        var parameters = DAXParameters()
        parameters.set(.conditionExpression, bytes: expressions.condition)
        writeOptions(options, to: &parameters)
        parameters.write(to: &writer)
        return DAXPreparedRequest(method: .deleteItem, arguments: writer.bytes, read: writeReader(key: request.key, schema: schema,
                                                                                                   returnValues: options.returnValues))
    }

    /// ReturnValues, capacity and item collection sizes. DAX has no parameter for ReturnValuesOnConditionCheckFailure
    /// outside transactions.
    private static func writeOptions(_ options: DynamoDBWriteOptions, to parameters: inout DAXParameters) {
        parameters.set(.returnValues, int: DAXCodes.returnValues(options.returnValues))
        parameters.set(.returnConsumedCapacity, int: DAXCodes.returnConsumedCapacity(options.returnConsumedCapacity))
        parameters.set(.returnItemCollectionMetrics, int: DAXCodes.returnItemCollectionMetrics(options.returnItemCollectionMetrics))
    }

    /// Reads a PutItem's, UpdateItem's or DeleteItem's reply: ALL_OLD and ALL_NEW come back as the item's attributes
    /// besides the key (the key is put back), UPDATED_OLD and UPDATED_NEW as a list's number and a map of places in it.
    private static func writeReader(key: DynamoDBItem, schema: DAXKeySchema, returnValues: DynamoDBReturnValues?)
        -> @Sendable ([DAXCBORItem], any DAXLookups) async throws -> DynamoDBWriteItemReply {
        { values, lookups in
            guard let reply = values.first, !reply.isNull else { return DynamoDBWriteItemReply() }
            var attributes: DynamoDBItem?
            if let returned = reply.member(2), !returned.isNull {
                guard let bytes = returned.bytes else { throw DAXUnreadableReply("returned attributes that aren't a byte string") }
                switch returnValues {
                case .updatedOld?, .updatedNew?:
                    attributes = try await DAXReplies.updatedAttributes(bytes, lookups: lookups)
                default:
                    attributes = try await DAXReplies.item(values: bytes, key: key, lookups: lookups)
                }
            }
            return DynamoDBWriteItemReply(attributes: attributes, consumedCapacity: try DAXReplies.simpleCapacity(reply.member(1) ?? .null),
                                          itemCollectionMetrics: try DAXReplies.itemCollectionMetrics(reply.member(3), partitionKey: schema.partition.name))
        }
    }

    // MARK: Pages

    static func query(_ request: DynamoDBQueryRequest, on lookups: any DAXLookups) async throws -> DAXPreparedRequest<DynamoDBItemPage> {
        let operation = DAXMethod.query.operation
        let options = request.options
        let expressions = try DAXCompiledExpressions.compile(
            DynamoDBExpressionTexts(keyCondition: request.keyConditionExpression, filter: options.filterExpression,
                                    projection: options.projectionExpression, attributes: options.expressionAttributes),
            operation: operation)
        let schema = try await lookups.keySchema(request.tableName)
        var writer = DAXCBORWriter()
        writer.byteString(Array(request.tableName.utf8))
        if let keyCondition = expressions.keyCondition {
            writer.byteString(keyCondition)
        } else {
            writer.null()
        }
        var parameters = try pageParameters(options, expressions: expressions, schema: schema, operation: operation)
        parameters.set(.scanIndexForward, int: request.scanIndexForward == false ? 0 : nil)
        parameters.write(to: &writer)
        return DAXPreparedRequest(method: .query, arguments: writer.bytes,
                                  read: pageReader(schema: schema, isIndex: options.indexName != nil, paths: expressions.projectionPaths))
    }

    static func scan(_ request: DynamoDBScanRequest, on lookups: any DAXLookups) async throws -> DAXPreparedRequest<DynamoDBItemPage> {
        let operation = DAXMethod.scan.operation
        let options = request.options
        let expressions = try DAXCompiledExpressions.compile(
            DynamoDBExpressionTexts(filter: options.filterExpression, projection: options.projectionExpression, attributes: options.expressionAttributes),
            operation: operation)
        let schema = try await lookups.keySchema(request.tableName)
        var writer = DAXCBORWriter()
        writer.byteString(Array(request.tableName.utf8))
        var parameters = try pageParameters(options, expressions: expressions, schema: schema, operation: operation)
        parameters.set(.segment, int: request.segment)
        parameters.set(.totalSegments, int: request.totalSegments)
        parameters.write(to: &writer)
        return DAXPreparedRequest(method: .scan, arguments: writer.bytes,
                                  read: pageReader(schema: schema, isIndex: options.indexName != nil, paths: expressions.projectionPaths))
    }

    /// A Query's or Scan's parameters. The start key is key bytes for the table, and a map of every key attribute
    /// (the table's and the index's) for an index.
    private static func pageParameters(_ options: DynamoDBReadOptions, expressions: DAXCompiledExpressions, schema: DAXKeySchema,
                                       operation: String) throws(DynamoDBError) -> DAXParameters {
        var parameters = DAXParameters()
        parameters.set(.projectionExpression, bytes: expressions.projection)
        parameters.set(.consistentRead, int: options.consistentRead == true ? 1 : nil)
        parameters.set(.returnConsumedCapacity, int: DAXCodes.returnConsumedCapacity(options.returnConsumedCapacity))
        if let start = options.exclusiveStartKey {
            if options.indexName != nil {
                parameters.set(.exclusiveStartKey, bytes: DAXKeys.encodeCompound(start))
            } else {
                parameters.set(.exclusiveStartKey, bytes: try keyBytes(start, schema: schema, operation: operation))
            }
        }
        parameters.set(.filterExpression, bytes: expressions.filter)
        parameters.set(.indexName, bytes: options.indexName.map { Array($0.utf8) })
        parameters.set(.limit, int: options.limit)
        parameters.set(.select, int: DAXCodes.select(options.select))
        return parameters
    }

    /// Reads a page: each item is its table key's bytes and its other attributes' bytes, or a projected item.
    private static func pageReader(schema: DAXKeySchema, isIndex: Bool, paths: [DynamoDBAttributePath]?)
        -> @Sendable ([DAXCBORItem], any DAXLookups) async throws -> DynamoDBItemPage {
        { values, lookups in
            guard let reply = values.first, !reply.isNull else { return DynamoDBItemPage(items: []) }
            guard reply.map != nil else { throw DAXUnreadableReply("a page that isn't a map") }
            var items: [DynamoDBItem] = []
            for entry in reply.member(7)?.array ?? [] {
                items.append(try await readPageItem(entry, schema: schema, paths: paths, lookups: lookups))
            }
            var lastKey: DynamoDBItem?
            if let last = reply.member(9), !last.isNull {
                guard let bytes = last.bytes else { throw DAXUnreadableReply("a last key that isn't a byte string") }
                do {
                    lastKey = isIndex ? try DAXKeys.decodeCompound(bytes) : try DAXKeys.decode(bytes, schema: schema)
                } catch {
                    throw DAXUnreadableReply(error)
                }
            }
            return DynamoDBItemPage(items: items, count: reply.member(8)?.int ?? items.count, scannedCount: reply.member(10)?.int, lastEvaluatedKey: lastKey,
                                    consumedCapacity: try DAXReplies.simpleCapacity(reply.member(1) ?? .null))
        }
    }

    /// One item of a page or a batch: `[key bytes, value bytes]`, or a projected item.
    private static func readPageItem(_ entry: DAXCBORItem, schema: DAXKeySchema, paths: [DynamoDBAttributePath]?, lookups: any DAXLookups) async throws
        -> DynamoDBItem {
        if let paths, entry.map != nil { return try DAXReplies.projected(entry, paths: paths) }
        guard let pair = entry.array, pair.count == 2, let keyBytes = pair[0].bytes, let valueBytes = pair[1].bytes else {
            throw DAXUnreadableReply("an item that isn't its key and values")
        }
        let key: DynamoDBItem
        do {
            key = try DAXKeys.decode(keyBytes, schema: schema)
        } catch {
            throw DAXUnreadableReply(error)
        }
        return try await DAXReplies.item(values: valueBytes, key: key, lookups: lookups)
    }

    /// An item reply: null, the item's other attributes as bytes (the key is put back), or a projected item.
    private static func readItem(_ item: DAXCBORItem?, key: DynamoDBItem, paths: [DynamoDBAttributePath]?, lookups: any DAXLookups) async throws
        -> DynamoDBItem? {
        guard let item, !item.isNull else { return nil }
        if let bytes = item.bytes { return try await DAXReplies.item(values: bytes, key: key, lookups: lookups) }
        if item.map != nil { return try DAXReplies.projected(item, paths: paths ?? []) }
        throw DAXUnreadableReply("an item that isn't bytes or a map")
    }

    // MARK: Batches

    static func batchGetItem(_ request: DynamoDBBatchGetItemRequest, on lookups: any DAXLookups) async throws
        -> DAXPreparedRequest<DynamoDBBatchGetItemReply> {
        let operation = DAXMethod.batchGetItem.operation
        let tables = request.requestItems.keys.sorted()
        var schemas: [String: DAXKeySchema] = [:]
        var paths: [String: [DynamoDBAttributePath]] = [:]
        var writer = DAXCBORWriter()
        writer.mapHeader(tables.count)
        for table in tables {
            guard let entry = request.requestItems[table] else { continue }
            let expressions = try DAXCompiledExpressions.compile(
                DynamoDBExpressionTexts(projection: entry.projectionExpression, names: entry.expressionAttributeNames), operation: operation)
            let schema = try await lookups.keySchema(table)
            schemas[table] = schema
            paths[table] = expressions.projectionPaths
            writer.text(table)
            writer.arrayHeader(3)
            writer.bool(entry.consistentRead == true)
            if let projection = expressions.projection {
                writer.byteString(projection)
            } else {
                writer.null()
            }
            writer.arrayHeader(entry.keys.count)
            for key in entry.keys { writer.byteString(try keyBytes(key, schema: schema, operation: operation)) }
        }
        var parameters = DAXParameters()
        parameters.set(.returnConsumedCapacity, int: DAXCodes.returnConsumedCapacity(request.returnConsumedCapacity))
        parameters.write(to: &writer)
        let requestItems = request.requestItems
        let knownSchemas = schemas
        let knownPaths = paths
        return DAXPreparedRequest(method: .batchGetItem, arguments: writer.bytes, read: { values, lookups in
            // The reply is a single null, or an array header saying 2 (the responses and the keys not read) followed by
            // the capacities as a third value.
            guard let first = values.first, !first.isNull else { return DynamoDBBatchGetItemReply() }
            guard let parts = first.array, parts.count == 2 else { throw DAXUnreadableReply("a BatchGetItem reply that isn't two maps") }
            var responses: [String: [DynamoDBItem]] = [:]
            for pair in parts[0].map ?? [] {
                guard let table = pair.key.text, let schema = knownSchemas[table] else { continue }
                let projected = knownPaths[table]
                var items: [DynamoDBItem] = []
                let entries = pair.value.array ?? []
                if let projected {
                    for entry in entries { items.append(try DAXReplies.projected(entry, paths: projected)) }
                } else {
                    var index = 0
                    while index + 1 < entries.count {
                        items.append(try await readPageItem(.array([entries[index], entries[index + 1]]), schema: schema, paths: nil, lookups: lookups))
                        index += 2
                    }
                }
                responses[table] = items
            }
            var unprocessed: [String: DynamoDBKeysAndAttributes] = [:]
            for pair in parts[1].map ?? [] {
                guard let table = pair.key.text, let schema = knownSchemas[table], let asked = requestItems[table] else { continue }
                var keys: [DynamoDBItem] = []
                for entry in pair.value.array ?? [] {
                    guard let bytes = entry.bytes else { continue }
                    do {
                        keys.append(try DAXKeys.decode(bytes, schema: schema))
                    } catch {
                        throw DAXUnreadableReply(error)
                    }
                }
                if !keys.isEmpty {
                    unprocessed[table] = DynamoDBKeysAndAttributes(keys: keys, consistentRead: asked.consistentRead, projectionExpression: asked.projectionExpression,
                                                                   expressionAttributeNames: asked.expressionAttributeNames)
                }
            }
            return DynamoDBBatchGetItemReply(responses: responses, unprocessedKeys: unprocessed,
                                             consumedCapacity: try DAXReplies.simpleCapacities(values.count > 1 ? values[1] : nil))
        })
    }

    static func batchWriteItem(_ request: DynamoDBBatchWriteItemRequest, on lookups: any DAXLookups) async throws
        -> DAXPreparedRequest<DynamoDBBatchWriteItemReply> {
        let operation = DAXMethod.batchWriteItem.operation
        let tables = request.requestItems.keys.sorted()
        var schemas: [String: DAXKeySchema] = [:]
        var writer = DAXCBORWriter()
        writer.mapHeader(tables.count)
        for table in tables {
            guard let writes = request.requestItems[table] else { continue }
            let schema = try await lookups.keySchema(table)
            schemas[table] = schema
            writer.text(table)
            writer.arrayHeader(writes.count * 2)
            for write in writes {
                switch write {
                case .put(let item):
                    writer.byteString(try keyBytes(ofItem: item, schema: schema, operation: operation))
                    writer.byteString(try await valueBytes(item, schema: schema, lookups: lookups))
                case .delete(let key):
                    writer.byteString(try keyBytes(key, schema: schema, operation: operation))
                    writer.null()
                }
            }
        }
        var parameters = DAXParameters()
        parameters.set(.returnConsumedCapacity, int: DAXCodes.returnConsumedCapacity(request.returnConsumedCapacity))
        parameters.set(.returnItemCollectionMetrics, int: DAXCodes.returnItemCollectionMetrics(request.returnItemCollectionMetrics))
        parameters.write(to: &writer)
        let knownSchemas = schemas
        return DAXPreparedRequest(method: .batchWriteItem, arguments: writer.bytes, read: { values, lookups in
            // Three bare values: the writes not made, the capacities and the item collection sizes.
            var unprocessed: [String: [DynamoDBWriteRequest]] = [:]
            for pair in values.first?.map ?? [] {
                guard let table = pair.key.text, let schema = knownSchemas[table] else { continue }
                let entries = pair.value.array ?? []
                var writes: [DynamoDBWriteRequest] = []
                var index = 0
                while index + 1 < entries.count {
                    guard let keyBytes = entries[index].bytes else { throw DAXUnreadableReply("an unprocessed write without its key") }
                    let key: DynamoDBItem
                    do {
                        key = try DAXKeys.decode(keyBytes, schema: schema)
                    } catch {
                        throw DAXUnreadableReply(error)
                    }
                    if let valueBytes = entries[index + 1].bytes {
                        writes.append(.put(item: try await DAXReplies.item(values: valueBytes, key: key, lookups: lookups)))
                    } else {
                        writes.append(.delete(key: key))
                    }
                    index += 2
                }
                if !writes.isEmpty { unprocessed[table] = writes }
            }
            return DynamoDBBatchWriteItemReply(unprocessedItems: unprocessed,
                                               consumedCapacity: try DAXReplies.simpleCapacities(values.count > 1 ? values[1] : nil),
                                               itemCollectionMetrics: try await DAXReplies.itemCollectionMetricsByTable(values.count > 2 ? values[2] : nil,
                                                                                                                       lookups: lookups))
        })
    }

    // MARK: Transactions

    static func transactGetItems(_ request: DynamoDBTransactGetItemsRequest, on lookups: any DAXLookups) async throws
        -> DAXPreparedRequest<DynamoDBTransactGetItemsReply> {
        let operation = DAXMethod.transactGetItems.operation
        var tableNames = DAXCBORWriter()
        var keys = DAXCBORWriter()
        var projections = DAXCBORWriter()
        tableNames.arrayHeader(request.transactItems.count)
        keys.arrayHeader(request.transactItems.count)
        projections.arrayHeader(request.transactItems.count)
        var allPaths: [[DynamoDBAttributePath]?] = []
        for get in request.transactItems {
            let expressions = try DAXCompiledExpressions.compile(
                DynamoDBExpressionTexts(projection: get.projectionExpression, names: get.expressionAttributeNames), operation: operation)
            let schema = try await lookups.keySchema(get.tableName)
            tableNames.byteString(Array(get.tableName.utf8))
            keys.byteString(try keyBytes(get.key, schema: schema, operation: operation))
            if let projection = expressions.projection {
                projections.byteString(projection)
            } else {
                projections.null()
            }
            allPaths.append(expressions.projectionPaths)
        }
        var writer = DAXCBORWriter()
        writer.raw(tableNames.bytes)
        writer.raw(keys.bytes)
        writer.raw(projections.bytes)
        var parameters = DAXParameters()
        parameters.set(.returnConsumedCapacity, int: DAXCodes.returnConsumedCapacity(request.returnConsumedCapacity))
        parameters.write(to: &writer)
        let requestKeys = request.transactItems.map(\.key)
        let knownPaths = allPaths
        return DAXPreparedRequest(method: .transactGetItems, arguments: writer.bytes, read: { values, lookups in
            guard let reply = values.first, !reply.isNull else {
                return DynamoDBTransactGetItemsReply(items: Array(repeating: nil, count: requestKeys.count))
            }
            guard let parts = reply.array, let entries = parts.first?.array else { throw DAXUnreadableReply("a TransactGetItems reply without its items") }
            var items: [DynamoDBItem?] = []
            for (index, entry) in entries.enumerated() {
                let key = index < requestKeys.count ? requestKeys[index] : [:]
                let paths = index < knownPaths.count ? knownPaths[index] : nil
                items.append(try await readItem(entry, key: key, paths: paths, lookups: lookups))
            }
            return DynamoDBTransactGetItemsReply(items: items, consumedCapacity: DAXReplies.extendedCapacities(parts.count > 1 ? parts[1] : nil))
        })
    }

    static func transactWriteItems(_ request: DynamoDBTransactWriteItemsRequest, on lookups: any DAXLookups) async throws
        -> DAXPreparedRequest<DynamoDBTransactWriteItemsReply> {
        let operation = DAXMethod.transactWriteItems.operation
        let count = request.transactItems.count
        var operations = DAXCBORWriter()
        var tableNames = DAXCBORWriter()
        var keys = DAXCBORWriter()
        var values = DAXCBORWriter()
        var returns = DAXCBORWriter()
        var conditions = DAXCBORWriter()
        var updates = DAXCBORWriter()
        operations.arrayHeader(count)
        tableNames.arrayHeader(count)
        keys.arrayHeader(count)
        values.arrayHeader(count)
        returns.arrayHeader(count)
        conditions.arrayHeader(count)
        updates.arrayHeader(count)
        var actionKeys: [DynamoDBItem] = []
        for action in request.transactItems {
            let schema = try await lookups.keySchema(action.tableName)
            let code: DAXCodes.TransactOperation
            let key: DynamoDBItem
            var item: DynamoDBItem?
            var texts: DynamoDBExpressionTexts
            let returnsItem: Bool
            switch action {
            case .conditionCheck(_, let actionKey, let condition, let attributes, let returnsOld):
                code = .check
                key = actionKey
                texts = DynamoDBExpressionTexts(condition: condition, attributes: attributes)
                returnsItem = returnsOld
            case .put(_, let putItem, let condition, let attributes, let returnsOld):
                code = .put
                key = putItem.only(schema.names)
                item = putItem
                texts = DynamoDBExpressionTexts(condition: condition, attributes: attributes)
                returnsItem = returnsOld
            case .update(_, let actionKey, let update, let condition, let attributes, let returnsOld):
                code = .partialUpdate
                key = actionKey
                texts = DynamoDBExpressionTexts(condition: condition, update: update, attributes: attributes)
                returnsItem = returnsOld
            case .delete(_, let actionKey, let condition, let attributes, let returnsOld):
                code = .delete
                key = actionKey
                texts = DynamoDBExpressionTexts(condition: condition, attributes: attributes)
                returnsItem = returnsOld
            }
            let expressions = try DAXCompiledExpressions.compile(texts, operation: operation)
            operations.int(code.rawValue)
            tableNames.byteString(Array(action.tableName.utf8))
            if let item {
                keys.byteString(try keyBytes(ofItem: item, schema: schema, operation: operation))
                values.byteString(try await valueBytes(item, schema: schema, lookups: lookups))
            } else {
                keys.byteString(try keyBytes(key, schema: schema, operation: operation))
                values.null()
            }
            returns.int(DAXCodes.returnOnConditionFailure(returnsItem))
            if let condition = expressions.condition { conditions.byteString(condition) } else { conditions.null() }
            if let update = expressions.update { updates.byteString(update) } else { updates.null() }
            actionKeys.append(key)
        }
        var writer = DAXCBORWriter()
        writer.raw(operations.bytes)
        writer.raw(tableNames.bytes)
        writer.raw(keys.bytes)
        writer.raw(values.bytes)
        // A place for return values, always null.
        writer.null()
        writer.raw(returns.bytes)
        writer.raw(conditions.bytes)
        writer.raw(updates.bytes)
        var parameters = DAXParameters()
        parameters.set(.returnConsumedCapacity, int: DAXCodes.returnConsumedCapacity(request.returnConsumedCapacity))
        parameters.set(.returnItemCollectionMetrics, int: DAXCodes.returnItemCollectionMetrics(request.returnItemCollectionMetrics))
        parameters.set(.clientRequestToken, text: request.clientRequestToken ?? UUID().uuidString)
        parameters.write(to: &writer)
        let knownKeys = actionKeys
        return DAXPreparedRequest(method: .transactWriteItems, arguments: writer.bytes, read: { values, lookups in
            // [[], capacities, item collection sizes by table]
            guard let reply = values.first, let parts = reply.array else { return DynamoDBTransactWriteItemsReply() }
            return DynamoDBTransactWriteItemsReply(consumedCapacity: DAXReplies.extendedCapacities(parts.count > 1 ? parts[1] : nil),
                                                   itemCollectionMetrics: try await DAXReplies.itemCollectionMetricsByTable(parts.count > 2 ? parts[2] : nil,
                                                                                                                           lookups: lookups))
        }, reasons: { reasons, lookups in
            var result: [DynamoDBCancellationReason] = []
            for (index, reason) in reasons.enumerated() {
                var item: DynamoDBItem?
                if let bytes = reason.item {
                    item = try await DAXReplies.item(values: bytes, key: index < knownKeys.count ? knownKeys[index] : [:], lookups: lookups)
                }
                result.append(DynamoDBCancellationReason(code: reason.code ?? "None", message: reason.message, item: item))
            }
            return result
        })
    }

    // MARK: Keys and values

    /// A key's bytes; a key that doesn't match the table's schema is a `ValidationException` in DynamoDB's words.
    static func keyBytes(_ key: DynamoDBItem, schema: DAXKeySchema, operation: String) throws(DynamoDBError) -> [UInt8] {
        do {
            return try DAXKeys.encode(key, schema: schema)
        } catch {
            throw DynamoDBError(code: "ValidationException", message: error.message, status: 400, service: .daxManagement, operation: operation)
        }
    }

    /// The bytes of an item's key.
    static func keyBytes(ofItem item: DynamoDBItem, schema: DAXKeySchema, operation: String) throws(DynamoDBError) -> [UInt8] {
        do {
            return try DAXKeys.encode(keyOf: item, schema: schema)
        } catch {
            throw DynamoDBError(code: "ValidationException", message: error.message, status: 400, service: .daxManagement, operation: operation)
        }
    }

    /// The bytes of an item's attributes besides the key, with its names' list number from the node.
    static func valueBytes(_ item: DynamoDBItem, schema: DAXKeySchema, lookups: any DAXLookups) async throws -> [UInt8] {
        let names = DAXKeys.nonKeyNames(of: item, schema: schema)
        let listID = names.isEmpty ? 1 : try await lookups.attributeListID(names)
        return DAXKeys.encodeValues(item, names: names, listID: listID)
    }
}
