import Foundation
import PuggleDBKit

/// What the front changes in bodies on their way to and from DynamoDB local, and the headers every reply gets.
///
/// DynamoDB local's ARNs always name the region `ddblocal` and the account `000000000000`, and its stream records say
/// `"awsRegion":"ddblocal"` (observed with 3.3.2; [usage] says regions and accounts aren't kept apart at the client
/// level). The stand-in writes the request's region and account into them, both ways, as bytes: item data is never
/// decoded and encoded again.
/// [usage] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/DynamoDBLocal.UsageNotes.html
package enum DynamoDBStandInRewrite {
    /// What starts every ARN DynamoDB local writes.
    package static let localARNPrefix = "arn:aws:dynamodb:ddblocal:000000000000:"

    /// What starts the ARNs of `account`'s DynamoDB resources in `region`: "arn:aws:dynamodb:us-east-1:123456789012:".
    package static func arnPrefix(region: String, account: String) -> String {
        "arn:\(DynamoDBStandInHosts.partition(ofRegion: region)):dynamodb:\(region):\(account):"
    }

    /// A reply body from DynamoDB local as the caller in `region` and `account` sees it: its ARNs and stream records'
    /// `awsRegion` name them.
    package static func toCaller(_ body: Data, region: String, account: String) -> Data {
        var data = replacing(body, Array(localARNPrefix.utf8), with: Array(arnPrefix(region: region, account: account).utf8))
        data = replacing(data, Array("\"awsRegion\":\"ddblocal\"".utf8), with: Array("\"awsRegion\":\"\(region)\"".utf8))
        return data
    }

    /// A request body as DynamoDB local takes it: every JSON string that starts with an ARN of the caller's own region
    /// and account (a table, index or stream ARN, a shard iterator) starts with DynamoDB local's instead. A value inside
    /// an item that starts that way is stored in DynamoDB local's form and given back in the caller's, so it reads back
    /// the same.
    package static func toLocal(_ body: Data, region: String, account: String) -> Data {
        replacing(body, Array(("\"" + arnPrefix(region: region, account: account)).utf8), with: Array(("\"" + localARNPrefix).utf8))
    }

    /// `data` with every `pattern` replaced; the same bytes when there's none.
    package static func replacing(_ data: Data, _ pattern: [UInt8], with replacement: [UInt8]) -> Data {
        guard !pattern.isEmpty, data.firstRange(of: pattern) != nil else { return data }
        return Data(data.replacing(pattern, with: replacement))
    }

    /// A parsed ARN of a DynamoDB resource: `arn:aws:dynamodb:us-east-1:123456789012:table/Music/stream/…`.
    package struct ARN: Sendable, Hashable {
        package var partition: String
        package var region: String
        package var account: String
        /// What follows the account: "table/Music", "table/Music/index/ByGenre", "table/Music/stream/2026-…".
        package var resource: String

        /// The ARN `text` holds, when it's a DynamoDB one; nil for anything else (a table's name).
        package init?(_ text: String) {
            let parts = text.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
            guard parts.count == 6, parts[0] == "arn", parts[2] == "dynamodb" else { return nil }
            partition = String(parts[1])
            region = String(parts[3])
            account = String(parts[4])
            resource = String(parts[5])
        }

        /// The table it names: "Music" for every ARN under `table/Music`; nil for a backup-only or other resource.
        package var table: String? {
            guard resource.hasPrefix("table/") else { return nil }
            return resource.dropFirst("table/".count).split(separator: "/", maxSplits: 1).first.map(String.init)
        }
    }

    /// The ARNs a request names its tables and streams by, in the members DynamoDB takes them in: `TableName` (a name or
    /// an ARN), `TableArn`, `ResourceArn`, `StreamArn`, `SourceTableArn`, `RequestItems`' keys, the table names in
    /// `TransactItems`, and the stream a `ShardIterator` belongs to.
    package static func namedARNs(in body: DynamoDBStandInJSON) -> [ARN] {
        var texts: [String] = []
        for member in ["TableName", "TableArn", "ResourceArn", "StreamArn", "SourceTableArn"] {
            if let text = body[member]?.string { texts.append(text) }
        }
        if let iterator = body["ShardIterator"]?.string { texts.append(String(iterator.prefix { $0 != "|" })) }
        if let items = body["RequestItems"]?.object { texts += items.keys }
        for action in body["TransactItems"]?.array ?? [] {
            for (_, value) in action.object ?? [:] {
                if let name = value["TableName"]?.string { texts.append(name) }
            }
        }
        return texts.compactMap(ARN.init)
    }

    /// The table a request is about, for events: its `TableName` (from an ARN too), else the table of its other ARNs.
    package static func table(in body: DynamoDBStandInJSON) -> String? {
        if let name = body["TableName"]?.string { return ARN(name)?.table ?? name }
        return namedARNs(in: body).lazy.compactMap(\.table).first
    }

    // MARK: Headers

    /// A new request ID in AWS's form: 52 upper-case letters and digits, as in the developer guide's example
    /// ("LDM6CJP8RMQ1FHKSC1RBVJFPNVV4KQNSO5AEMF66Q9ASUAAJG"). DynamoDB local sends a UUID.
    package static func requestID() -> String {
        let characters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<52).map { _ in characters[Int(generator.next(upperBound: UInt64(characters.count)))] })
    }

    /// `x-amz-crc32`: the CRC-32 (IEEE) of the body as sent, in decimal [lowlevel].
    /// [lowlevel] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Programming.LowLevelAPI.html
    package static func crc32(_ body: Data) -> String {
        String(RedisDecompressChecksum.crc32(body))
    }
}
