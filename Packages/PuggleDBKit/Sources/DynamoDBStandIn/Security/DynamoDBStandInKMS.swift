import AuroraStandIn
import CryptoKit
import Foundation
import os

/// AWS KMS as far as DynamoDB's encryption settings need it [kms-api]: ListKeys, ListAliases and DescribeKey over AWS
/// KMS's JSON 1.1 protocol (`TrentService.<Op>`), with each account's keys in each region seeded the same way:
/// - `alias/puggledb-test`, a customer managed key, enabled;
/// - `alias/puggledb-disabled`, a customer managed key, disabled;
/// - `alias/aws/dynamodb`, AWS's predefined alias for DynamoDB's AWS managed key, which has no key until a table is
///   encrypted with it or DescribeKey names it, as AWS makes the key the first time it's used [list-aliases].
///
/// [kms-api] https://docs.aws.amazon.com/kms/latest/APIReference/API_DescribeKey.html
/// [list-aliases] https://docs.aws.amazon.com/kms/latest/APIReference/API_ListAliases.html
package final class DynamoDBStandInKMS: DynamoDBStandInAreaState {
    /// One key.
    package struct Key: Sendable, Hashable {
        package var id: String
        package var arn: String
        package var alias: String
        package var description: String
        /// "AWS" or "CUSTOMER".
        package var manager: String
        package var isEnabled: Bool
        package var created: Date
    }

    private struct Place: Hashable {
        var account: String
        var region: String
    }

    private let storage = OSAllocatedUnfairLock<[Place: [Key]]>(initialState: [:])

    package init() {}

    /// The alias of DynamoDB's AWS managed key.
    package static let managedAlias = "alias/aws/dynamodb"
    /// The seeded customer managed keys: alias, description, enabled.
    static let seeded: [(alias: String, description: String, isEnabled: Bool)] = [
        ("alias/puggledb-test", "PuggleDB test key", true),
        ("alias/puggledb-disabled", "PuggleDB disabled test key", false),
    ]
    /// When every seeded key was made, as AWS reports it.
    static let seedDate = Date(timeIntervalSince1970: 1_735_689_600)

    /// The account's keys in the region, the seeded ones made the first time they're asked for.
    package func keys(account: String, region: String) -> [Key] {
        storage.withLock { storage in
            Self.seed(&storage, Place(account: account, region: region))
        }
    }

    /// DynamoDB's AWS managed key in the account and region, made now if it isn't there yet.
    package func managedKey(account: String, region: String) -> Key {
        storage.withLock { storage in
            let place = Place(account: account, region: region)
            let keys = Self.seed(&storage, place)
            if let key = keys.first(where: { $0.alias == Self.managedAlias }) { return key }
            let key = Self.key(account: account, region: region, alias: Self.managedAlias,
                               description: "Default key that protects my DynamoDB data when no other key is defined", manager: "AWS", isEnabled: true,
                               created: Date())
            storage[place, default: []].append(key)
            return key
        }
    }

    /// The key `identifier` names (a key ID, a key ARN, an alias name or an alias ARN) in the account and region; nil
    /// when there's none. DynamoDB's AWS managed key's alias makes the key when it isn't there yet.
    package func key(_ identifier: String, account: String, region: String) -> Key? {
        let partition = DynamoDBStandInHosts.partition(ofRegion: region)
        var name = identifier
        let aliasPrefix = "arn:\(partition):kms:\(region):\(account):"
        if name.hasPrefix(aliasPrefix) { name = String(name.dropFirst(aliasPrefix.count)) }
        if name == Self.managedAlias { return managedKey(account: account, region: region) }
        if name.hasPrefix("key/") { name = String(name.dropFirst(4)) }
        return keys(account: account, region: region).first { $0.id == name || $0.alias == name }
    }

    private static func seed(_ storage: inout [Place: [Key]], _ place: Place) -> [Key] {
        if let keys = storage[place] { return keys }
        let keys = seeded.map { key(account: place.account, region: place.region, alias: $0.alias, description: $0.description, manager: "CUSTOMER",
                                    isEnabled: $0.isEnabled, created: seedDate) }
        storage[place] = keys
        return keys
    }

    /// A key whose ID is made from the account, region and alias, so every run names it the same way.
    private static func key(account: String, region: String, alias: String, description: String, manager: String, isEnabled: Bool, created: Date) -> Key {
        let digest = Array(SHA256.hash(data: Data("kms|\(account)|\(region)|\(alias)".utf8)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let parts = [hex.prefix(8), hex.dropFirst(8).prefix(4), hex.dropFirst(12).prefix(4), hex.dropFirst(16).prefix(4), hex.dropFirst(20)]
        let id = parts.map(String.init).joined(separator: "-")
        let partition = DynamoDBStandInHosts.partition(ofRegion: region)
        return Key(id: id, arn: "arn:\(partition):kms:\(region):\(account):key/\(id)", alias: alias, description: description, manager: manager,
                   isEnabled: isEnabled, created: created)
    }

    // MARK: The service

    /// The front's hook: AWS KMS, by signing name.
    package static let services: [String: DynamoDBStandInServiceHandler] = ["kms": answer]

    static let answer: DynamoDBStandInServiceHandler = { call in
        let kms = call.front.state(DynamoDBStandInKMS.self)
        let reply: Result<DynamoDBStandInJSON, KMSError>
        switch call.target {
        case "TrentService.ListKeys": reply = kms.listKeys(call)
        case "TrentService.ListAliases": reply = kms.listAliases(call)
        case "TrentService.DescribeKey": reply = kms.describeKey(call)
        default:
            reply = .failure(KMSError(code: "UnsupportedOperationException", message: DynamoDBStandInRules.gapSentence("AWS KMS's \(call.operation)")))
            call.front.events.record(.gap(what: "kms " + call.operation))
        }
        switch reply {
        case .success(let json):
            return StandInHTTPServer.Response(status: 200, headers: [("x-amzn-RequestId", call.requestID), ("Content-Type", "application/x-amz-json-1.1")],
                                              body: json.data)
        case .failure(let error):
            return DynamoDBStandInFront.serviceError(code: error.code, message: error.message, status: 400, target: call.target, requestID: call.requestID)
        }
    }

    struct KMSError: Error {
        var code: String
        var message: String
    }

    private func page<T>(_ items: [T], call: DynamoDBStandInCall) -> Result<(items: ArraySlice<T>, next: String?), KMSError> {
        let limit = call.body["Limit"]?.int ?? 100
        guard (1...1000).contains(limit) else {
            return .failure(KMSError(code: "ValidationException",
                                     message: "1 validation error detected: Value '\(limit)' at 'limit' failed to satisfy constraint: Member must have value "
                                        + "less than or equal to 1000"))
        }
        let start = call.body["Marker"]?.string.flatMap(Int.init) ?? 0
        guard (0...items.count).contains(start) else { return .failure(KMSError(code: "InvalidMarkerException", message: "Invalid marker")) }
        let end = min(start + limit, items.count)
        return .success((items[start..<end], end < items.count ? String(end) : nil))
    }

    private func listKeys(_ call: DynamoDBStandInCall) -> Result<DynamoDBStandInJSON, KMSError> {
        page(keys(account: call.account, region: call.region), call: call).map { page in
            var reply: [String: DynamoDBStandInJSON] = [
                "Keys": .array(page.items.map { .object(["KeyId": .string($0.id), "KeyArn": .string($0.arn)]) }), "Truncated": .bool(page.next != nil),
            ]
            if let next = page.next { reply["NextMarker"] = .string(next) }
            return .object(reply)
        }
    }

    private func listAliases(_ call: DynamoDBStandInCall) -> Result<DynamoDBStandInJSON, KMSError> {
        let keys = keys(account: call.account, region: call.region)
        let partition = DynamoDBStandInHosts.partition(ofRegion: call.region)
        var aliases: [DynamoDBStandInJSON] = []
        let managed = keys.first { $0.alias == Self.managedAlias }
        var entries: [(alias: String, key: Key?)] = [(Self.managedAlias, managed)]
        entries += keys.filter { $0.alias != Self.managedAlias }.map { ($0.alias, $0) }
        if let wanted = call.body["KeyId"]?.string {
            guard let key = key(wanted, account: call.account, region: call.region) else {
                return .failure(KMSError(code: "NotFoundException", message: "Key '\(wanted)' does not exist"))
            }
            entries = entries.filter { $0.key?.id == key.id }
        }
        for entry in entries.sorted(by: { $0.alias < $1.alias }) {
            var alias: [String: DynamoDBStandInJSON] = [
                "AliasName": .string(entry.alias), "AliasArn": .string("arn:\(partition):kms:\(call.region):\(call.account):\(entry.alias)"),
            ]
            if let key = entry.key {
                alias["TargetKeyId"] = .string(key.id)
                alias["CreationDate"] = .number(String(Int(key.created.timeIntervalSince1970)))
                alias["LastUpdatedDate"] = .number(String(Int(key.created.timeIntervalSince1970)))
            }
            aliases.append(.object(alias))
        }
        return page(aliases, call: call).map { page in
            var reply: [String: DynamoDBStandInJSON] = ["Aliases": .array(Array(page.items)), "Truncated": .bool(page.next != nil)]
            if let next = page.next { reply["NextMarker"] = .string(next) }
            return .object(reply)
        }
    }

    private func describeKey(_ call: DynamoDBStandInCall) -> Result<DynamoDBStandInJSON, KMSError> {
        guard let identifier = call.body["KeyId"]?.string, !identifier.isEmpty else {
            return .failure(KMSError(code: "ValidationException",
                                     message: "1 validation error detected: Value null at 'keyId' failed to satisfy constraint: Member must not be null"))
        }
        guard let key = key(identifier, account: call.account, region: call.region) else {
            let partition = DynamoDBStandInHosts.partition(ofRegion: call.region)
            if identifier.contains("alias/") {
                let arn = identifier.hasPrefix("arn:") ? identifier : "arn:\(partition):kms:\(call.region):\(call.account):\(identifier)"
                return .failure(KMSError(code: "NotFoundException", message: "Alias \(arn) is not found."))
            }
            let arn = identifier.hasPrefix("arn:") ? identifier : "arn:\(partition):kms:\(call.region):\(call.account):key/\(identifier)"
            return .failure(KMSError(code: "NotFoundException", message: "Key '\(arn)' does not exist"))
        }
        let metadata: [String: DynamoDBStandInJSON] = [
            "AWSAccountId": .string(call.account), "KeyId": .string(key.id), "Arn": .string(key.arn),
            "CreationDate": .number(String(Int(key.created.timeIntervalSince1970))), "Enabled": .bool(key.isEnabled),
            "Description": .string(key.description), "KeyUsage": "ENCRYPT_DECRYPT", "KeyState": .string(key.isEnabled ? "Enabled" : "Disabled"),
            "Origin": "AWS_KMS", "KeyManager": .string(key.manager), "CustomerMasterKeySpec": "SYMMETRIC_DEFAULT", "KeySpec": "SYMMETRIC_DEFAULT",
            "EncryptionAlgorithms": ["SYMMETRIC_DEFAULT"], "MultiRegion": false,
        ]
        return .success(.object(["KeyMetadata": .object(metadata)]))
    }
}
