import Foundation

/// The ten item operations, which a connection's items go through: DynamoDB's own HTTP endpoint (`DynamoDBClient`), or
/// a DAX cluster's (DAX's client, for a DAX connection). Everything else (tables, PartiQL, backups…) goes through the
/// session's `client`, always the region's DynamoDB endpoint.
///
/// Each throws `DynamoDBError` with DynamoDB's code and message (a failed condition, a cancelled transaction with its
/// reasons, throttling that outlasted the tries), and `CancellationError` when the task is cancelled.
public protocol DynamoDBDataPlane: Sendable {
    func getItem(_ request: DynamoDBGetItemRequest) async throws -> DynamoDBGetItemReply
    func putItem(_ request: DynamoDBPutItemRequest) async throws -> DynamoDBWriteItemReply
    func updateItem(_ request: DynamoDBUpdateItemRequest) async throws -> DynamoDBWriteItemReply
    func deleteItem(_ request: DynamoDBDeleteItemRequest) async throws -> DynamoDBWriteItemReply
    func query(_ request: DynamoDBQueryRequest) async throws -> DynamoDBItemPage
    func scan(_ request: DynamoDBScanRequest) async throws -> DynamoDBItemPage
    /// One BatchGetItem; what DynamoDB didn't get to comes back in the reply (`DynamoDBBatches.getAll` asks again).
    func batchGetItem(_ request: DynamoDBBatchGetItemRequest) async throws -> DynamoDBBatchGetItemReply
    /// One BatchWriteItem; what DynamoDB didn't get to comes back in the reply (`DynamoDBBatches.writeAll` sends again).
    func batchWriteItem(_ request: DynamoDBBatchWriteItemRequest) async throws -> DynamoDBBatchWriteItemReply
    func transactGetItems(_ request: DynamoDBTransactGetItemsRequest) async throws -> DynamoDBTransactGetItemsReply
    func transactWriteItems(_ request: DynamoDBTransactWriteItemsRequest) async throws -> DynamoDBTransactWriteItemsReply
}

/// DynamoDB's HTTP endpoint serves the ten item operations as requests like any other.
extension DynamoDBClient: DynamoDBDataPlane {
    public func getItem(_ request: DynamoDBGetItemRequest) async throws -> DynamoDBGetItemReply { try await send(request) }
    public func putItem(_ request: DynamoDBPutItemRequest) async throws -> DynamoDBWriteItemReply { try await send(request) }
    public func updateItem(_ request: DynamoDBUpdateItemRequest) async throws -> DynamoDBWriteItemReply { try await send(request) }
    public func deleteItem(_ request: DynamoDBDeleteItemRequest) async throws -> DynamoDBWriteItemReply { try await send(request) }
    public func query(_ request: DynamoDBQueryRequest) async throws -> DynamoDBItemPage { try await send(request) }
    public func scan(_ request: DynamoDBScanRequest) async throws -> DynamoDBItemPage { try await send(request) }
    public func batchGetItem(_ request: DynamoDBBatchGetItemRequest) async throws -> DynamoDBBatchGetItemReply { try await send(request) }
    public func batchWriteItem(_ request: DynamoDBBatchWriteItemRequest) async throws -> DynamoDBBatchWriteItemReply { try await send(request) }
    public func transactGetItems(_ request: DynamoDBTransactGetItemsRequest) async throws -> DynamoDBTransactGetItemsReply { try await send(request) }
    public func transactWriteItems(_ request: DynamoDBTransactWriteItemsRequest) async throws -> DynamoDBTransactWriteItemsReply { try await send(request) }
}
