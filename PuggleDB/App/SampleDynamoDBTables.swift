#if DEBUG
import Foundation

/// The made-up account's tables as they start (`SampleDynamoDBAccount.initialState`), described as DescribeTable
/// describes them, with their items in DynamoDB JSON:
/// - `orders`: on-demand; partition key customerId (S), sort key orderDate (S); global index `status-index` (status,
///   orderDate; every attribute) and local index `by-total` (customerId, total N; keys only). Six orders.
/// - `customers`: provisioned at 5 read and 5 write; partition key customerId (S). Four customers.
/// - `events`: on-demand; partition key deviceId (S), sort key ts (N); a stream of new and old images. Five events.
/// - `products`: on-demand, Standard-IA, deletion protection on; partition key sku (S). Three products.
nonisolated enum SampleDynamoDBTables {
    /// When the tables were made: 1 June 2026, 09:00 UTC.
    static let created = 1_780_304_400.0

    static var all: [SampleDynamoDBTable] { [orders, customers, events, products] }

    /// Each table's ID, as DynamoDB gives every table one when it's made.
    static let tableIDs = [
        "orders": "5d0c2b1e-7a43-4f0e-9b2a-1c3d4e5f6a01", "customers": "5d0c2b1e-7a43-4f0e-9b2a-1c3d4e5f6a02",
        "events": "5d0c2b1e-7a43-4f0e-9b2a-1c3d4e5f6a03", "products": "5d0c2b1e-7a43-4f0e-9b2a-1c3d4e5f6a04",
    ]

    // MARK: Pieces

    static func key(_ name: String, _ type: String) -> [String: Any] { ["AttributeName": name, "KeyType": type] }
    static func attribute(_ name: String, _ type: String) -> [String: Any] { ["AttributeName": name, "AttributeType": type] }
    static func s(_ text: String) -> [String: Any] { ["S": text] }
    static func n(_ number: String) -> [String: Any] { ["N": number] }

    /// A table's description without the counts, which follow its items.
    static func table(_ name: String, keys: [[String: Any]], attributes: [[String: Any]], billing: String = "PAY_PER_REQUEST",
                      read: Int = 0, write: Int = 0, extra: [String: Any] = [:]) -> [String: Any] {
        var description: [String: Any] = [
            "TableName": name,
            "TableArn": SampleDynamoDB.tableARN(name),
            "TableId": tableIDs[name] ?? "00000000-0000-4000-8000-000000000000",
            "TableStatus": "ACTIVE",
            "CreationDateTime": created,
            "KeySchema": keys,
            "AttributeDefinitions": attributes,
            "ProvisionedThroughput": ["NumberOfDecreasesToday": 0, "ReadCapacityUnits": read, "WriteCapacityUnits": write],
            "BillingModeSummary": ["BillingMode": billing],
            "DeletionProtectionEnabled": false,
        ]
        for (field, value) in extra { description[field] = value }
        return description
    }

    // MARK: The tables

    static var orders: SampleDynamoDBTable {
        let statusIndex: [String: Any] = [
            "IndexName": "status-index", "IndexArn": SampleDynamoDB.tableARN("orders") + "/index/status-index",
            "KeySchema": [key("status", "HASH"), key("orderDate", "RANGE")], "Projection": ["ProjectionType": "ALL"],
            "IndexStatus": "ACTIVE", "ProvisionedThroughput": ["NumberOfDecreasesToday": 0, "ReadCapacityUnits": 0, "WriteCapacityUnits": 0],
        ]
        let byTotal: [String: Any] = [
            "IndexName": "by-total", "IndexArn": SampleDynamoDB.tableARN("orders") + "/index/by-total",
            "KeySchema": [key("customerId", "HASH"), key("total", "RANGE")], "Projection": ["ProjectionType": "KEYS_ONLY"],
        ]
        let description = table("orders", keys: [key("customerId", "HASH"), key("orderDate", "RANGE")],
                                attributes: [attribute("customerId", "S"), attribute("orderDate", "S"), attribute("status", "S"),
                                             attribute("total", "N")],
                                extra: ["GlobalSecondaryIndexes": [statusIndex], "LocalSecondaryIndexes": [byTotal]])
        func order(_ customer: String, _ date: String, _ status: String, _ total: String, _ items: [String]) -> [String: Any] {
            ["customerId": s(customer), "orderDate": s(date), "status": s(status), "total": n(total),
             "items": ["L": items.map { s($0) }], "gift": ["BOOL": false]]
        }
        return SampleDynamoDBTable(description: description, items: [
            order("c-100", "2026-05-02T10:15:00Z", "SHIPPED", "42.50", ["harness", "leash"]),
            order("c-100", "2026-05-20T08:01:00Z", "PENDING", "19.99", ["chew toy"]),
            order("c-101", "2026-04-11T16:40:00Z", "DELIVERED", "120.00", ["bed", "blanket", "bowl"]),
            order("c-102", "2026-05-29T12:00:00Z", "PENDING", "7.25", ["treats"]),
            order("c-103", "2026-03-30T09:30:00Z", "CANCELLED", "64.10", ["coat"]),
            order("c-103", "2026-05-31T19:45:00Z", "SHIPPED", "12345678901234567890.12345678901234567", ["crown"]),
        ])
    }

    static var customers: SampleDynamoDBTable {
        let description = table("customers", keys: [key("customerId", "HASH")], attributes: [attribute("customerId", "S")],
                                billing: "PROVISIONED", read: 5, write: 5)
        func customer(_ id: String, _ name: String, _ city: String, _ tags: [String]) -> [String: Any] {
            ["customerId": s(id), "name": s(name), "address": ["M": ["city": s(city), "country": s("NZ")]], "tags": ["SS": tags]]
        }
        return SampleDynamoDBTable(description: description, items: [
            customer("c-100", "Biscuit", "Wellington", ["vip", "newsletter"]),
            customer("c-101", "Noodle", "Auckland", ["newsletter"]),
            customer("c-102", "Pickle", "Dunedin", ["new"]),
            customer("c-103", "Waffles", "Nelson", ["vip"]),
        ])
    }

    static var events: SampleDynamoDBTable {
        let label = "2026-06-01T09:00:00.000"
        let description = table("events", keys: [key("deviceId", "HASH"), key("ts", "RANGE")],
                                attributes: [attribute("deviceId", "S"), attribute("ts", "N")],
                                extra: ["StreamSpecification": ["StreamEnabled": true, "StreamViewType": "NEW_AND_OLD_IMAGES"],
                                        "LatestStreamLabel": label, "LatestStreamArn": SampleDynamoDB.tableARN("events") + "/stream/" + label])
        func event(_ device: String, _ ts: String, _ kind: String, _ payload: String) -> [String: Any] {
            ["deviceId": s(device), "ts": n(ts), "kind": s(kind), "payload": ["B": Data(payload.utf8).base64EncodedString()], "note": ["NULL": true]]
        }
        return SampleDynamoDBTable(description: description, items: [
            event("feeder-1", "1780304400", "fed", "{\"grams\":40}"),
            event("feeder-1", "1780326000", "fed", "{\"grams\":35}"),
            event("door-2", "1780310000", "opened", "{}"),
            event("door-2", "1780310060", "closed", "{}"),
            event("collar-7", "1780320000", "walk", "{\"km\":2.4}"),
        ])
    }

    static var products: SampleDynamoDBTable {
        let description = table("products", keys: [key("sku", "HASH")], attributes: [attribute("sku", "S")],
                                extra: ["DeletionProtectionEnabled": true, "TableClassSummary": ["TableClass": "STANDARD_INFREQUENT_ACCESS"]])
        func product(_ sku: String, _ name: String, _ price: String, _ sizes: [String]) -> [String: Any] {
            ["sku": s(sku), "name": s(name), "price": n(price), "sizes": ["NS": sizes]]
        }
        return SampleDynamoDBTable(description: description, items: [
            product("HAR-01", "Harness", "29.95", ["1", "2", "3"]),
            product("BED-02", "Bed", "89.00", ["2", "3"]),
            product("TRT-03", "Treats", "4.50", ["1"]),
        ])
    }
}
#endif
