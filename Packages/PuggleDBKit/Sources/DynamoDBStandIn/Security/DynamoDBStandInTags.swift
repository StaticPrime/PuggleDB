import AuroraStandIn
import Foundation
import os

/// Tags on tables [tagging]: TagResource, UntagResource and ListTagsOfResource, which DynamoDB local refuses
/// ("Tagging is not currently supported in DynamoDB Local."), and CreateTable's `Tags`, which the stand-in takes off
/// before DynamoDB local sees it. Tags belong to the table as it is: deleting it forgets them, so a table made again
/// under the name, or restored from a backup, has none.
///
/// [tagging] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Tagging.html
/// [tag-resource] https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_TagResource.html
package final class DynamoDBStandInTags: DynamoDBStandInAreaState {
    /// One tag.
    package struct Tag: Sendable, Hashable {
        package var key: String
        package var value: String

        package init(key: String, value: String) {
            self.key = key
            self.value = value
        }

        var json: DynamoDBStandInJSON { .object(["Key": .string(key), "Value": .string(value)]) }
    }

    package struct Key: Sendable, Hashable {
        package var account: String
        package var region: String
        package var table: String

        package init(account: String, region: String, table: String) {
            self.account = account
            self.region = region
            self.table = table
        }
    }

    private let storage = OSAllocatedUnfairLock<[Key: [Tag]]>(initialState: [:])

    package init() {}

    /// A table's tags, in the order they were first set.
    package func tags(of key: Key) -> [Tag] {
        storage.withLock { $0[key] ?? [] }
    }

    /// Sets `tags` on a table: a key it has gets the new value, a new key goes last. Throws when the table would have more
    /// than 50 tags or more than 10 KB of them.
    func add(_ tags: [Tag], to key: Key) throws(DynamoDBStandInError) {
        let refusal = storage.withLock { storage -> DynamoDBStandInError? in
            var current = storage[key] ?? []
            for tag in tags {
                if let index = current.firstIndex(where: { $0.key == tag.key }) {
                    current[index].value = tag.value
                } else {
                    current.append(tag)
                }
            }
            do throws(DynamoDBStandInError) {
                try Self.checkTotals(current)
            } catch {
                return error
            }
            storage[key] = current
            return nil
        }
        if let refusal { throw refusal }
    }

    /// Puts `tags` in place of a table's.
    func replace(_ tags: [Tag], for key: Key) {
        storage.withLock { $0[key] = tags.isEmpty ? nil : tags }
    }

    func remove(_ keys: [String], from key: Key) {
        storage.withLock { storage in
            storage[key]?.removeAll { keys.contains($0.key) }
        }
    }

    func forget(_ key: Key) {
        storage.withLock { _ = $0.removeValue(forKey: key) }
    }

    /// How many tags ListTagsOfResource gives a page.
    static let pageSize = 10
    static let maximumTags = 50
    static let maximumTotalBytes = 10 * 1024
    /// The characters a tag's key and value may have besides letters, digits and white space.
    static let symbols = CharacterSet(charactersIn: "+-=._:/")

    // MARK: Hooks

    package static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".TagResource": tagResource,
        DynamoDBStandInRouter.dynamoDBPrefix + ".UntagResource": untagResource,
        DynamoDBStandInRouter.dynamoDBPrefix + ".ListTagsOfResource": listTags,
    ]

    // MARK: Operations

    static func tagResource(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let key = try await table(of: call)
        guard let list = call.body["Tags"]?.array else {
            throw DynamoDBStandInRules.tagsMissing.error()
        }
        let tags = try list.map(tag)
        try call.front.state(DynamoDBStandInTags.self).add(tags, to: key)
        return DynamoDBStandInReply(body: Data())
    }

    static func untagResource(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let key = try await table(of: call)
        guard let keys = call.body["TagKeys"]?.array?.compactMap(\.string) else {
            throw DynamoDBStandInRules.tagKeysMissing.error()
        }
        call.front.state(DynamoDBStandInTags.self).remove(keys, from: key)
        return DynamoDBStandInReply(body: Data())
    }

    static func listTags(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let key = try await table(of: call)
        let tags = call.front.state(DynamoDBStandInTags.self).tags(of: key)
        let start = call.body["NextToken"]?.string.flatMap(Int.init) ?? 0
        guard (0...tags.count).contains(start) else { throw DynamoDBStandInRules.tagsBadToken.error() }
        let page = tags[start..<min(start + pageSize, tags.count)]
        var reply: [String: DynamoDBStandInJSON] = ["Tags": .array(page.map(\.json))]
        if start + pageSize < tags.count { reply["NextToken"] = .string(String(start + pageSize)) }
        return .json(.object(reply))
    }

    /// The table `ResourceArn` names: one of the caller's own, in the request's region, that DynamoDB local has.
    static func table(of call: DynamoDBStandInCall) async throws -> Key {
        guard let text = call.body["ResourceArn"]?.string, !text.isEmpty else { throw DynamoDBStandInRules.tagsArnMissing.error() }
        guard let arn = DynamoDBStandInRewrite.ARN(text), let table = arn.table, arn.resource == "table/" + table else {
            throw DynamoDBStandInRules.tagsInvalidArn.error(["arn": text])
        }
        try call.front.refuseOtherResources(call)
        do {
            _ = try await call.front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: call.region)
        } catch where error.code == "ResourceNotFoundException" {
            throw DynamoDBStandInRules.tagsNotFound.error(["arn": text])
        }
        return Key(account: call.account, region: call.region, table: table)
    }

    /// A tag from `{"Key": …, "Value": …}`, checked as AWS checks it.
    static func tag(_ json: DynamoDBStandInJSON) throws(DynamoDBStandInError) -> Tag {
        guard let key = json["Key"]?.string else { throw DynamoDBStandInRules.tagInvalid.error(["reason": "a tag has no Key"]) }
        let value = json["Value"]?.string ?? ""
        guard (1...128).contains(key.count) else { throw DynamoDBStandInRules.tagInvalid.error(["reason": "a tag's key is 1 to 128 characters"]) }
        guard value.count <= 256 else { throw DynamoDBStandInRules.tagInvalid.error(["reason": "a tag's value is at most 256 characters"]) }
        guard !key.lowercased().hasPrefix("aws:") else { throw DynamoDBStandInRules.tagReservedPrefix.error() }
        let allowed = CharacterSet.letters.union(.decimalDigits).union(.whitespaces).union(symbols)
        guard (key + value).unicodeScalars.allSatisfy(allowed.contains) else {
            throw DynamoDBStandInRules.tagInvalid.error(["reason": "a tag has a character other than letters, digits, white space and + - = . _ : /"])
        }
        return Tag(key: key, value: value)
    }

    static func checkTotals(_ tags: [Tag]) throws(DynamoDBStandInError) {
        guard tags.count <= maximumTags else { throw DynamoDBStandInRules.tagLimit.error() }
        guard tags.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count }) <= maximumTotalBytes else {
            throw DynamoDBStandInRules.tagLimit.error()
        }
    }
}
