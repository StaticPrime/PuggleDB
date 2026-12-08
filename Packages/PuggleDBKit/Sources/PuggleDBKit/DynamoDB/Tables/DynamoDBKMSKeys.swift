import Foundation

/// An AWS KMS alias as ListAliases gives it: "alias/orders-key" pointing at a key. AWS's own aliases start "alias/aws/";
/// one whose key AWS hasn't made yet has no target.
public struct DynamoDBKMSAlias: Hashable, Sendable {
    public var name: String
    public var arn: String?
    public var targetKeyID: String?

    public init(name: String, arn: String? = nil, targetKeyID: String? = nil) {
        self.name = name
        self.arn = arn
        self.targetKeyID = targetKeyID
    }

    /// One of AWS's predefined aliases, "alias/aws/<service>".
    public var isAWS: Bool { name.hasPrefix("alias/aws/") }
}

/// An AWS KMS key as DescribeKey tells it, with its aliases from ListAliases.
public struct DynamoDBKMSKey: Hashable, Sendable, Identifiable {
    public var keyID: String
    public var arn: String
    public var description: String
    /// "AWS" or "CUSTOMER".
    public var keyManager: String
    /// "Enabled", "Disabled", "PendingDeletion", …
    public var keyState: String
    /// "SYMMETRIC_DEFAULT", "RSA_2048", …
    public var keySpec: String
    /// "ENCRYPT_DECRYPT", "SIGN_VERIFY", …
    public var keyUsage: String
    public var isMultiRegion: Bool
    /// "alias/orders-key", sorted.
    public var aliases: [String]

    public var id: String { keyID }

    public init(keyID: String, arn: String, description: String = "", keyManager: String = "CUSTOMER", keyState: String = "Enabled",
                keySpec: String = "SYMMETRIC_DEFAULT", keyUsage: String = "ENCRYPT_DECRYPT", isMultiRegion: Bool = false, aliases: [String] = []) {
        self.keyID = keyID
        self.arn = arn
        self.description = description
        self.keyManager = keyManager
        self.keyState = keyState
        self.keySpec = keySpec
        self.keyUsage = keyUsage
        self.isMultiRegion = isMultiRegion
        self.aliases = aliases
    }

    /// A key DynamoDB can encrypt a table with, as a customer managed key: one of the account's own, enabled,
    /// symmetric and for encrypting.
    public var canEncryptTables: Bool {
        keyManager == "CUSTOMER" && keyState == "Enabled" && keySpec == "SYMMETRIC_DEFAULT" && keyUsage == "ENCRYPT_DECRYPT"
    }

    /// The name to show: its first alias without "alias/", else its key ID.
    public var displayName: String {
        aliases.first.map { String($0.dropFirst("alias/".count)) } ?? keyID
    }

    init?(metadata json: RelationalJSONValue?) {
        guard let json, let keyID = json.wireMember("KeyId")?.wireString else { return nil }
        self.keyID = keyID
        arn = json.wireMember("Arn")?.wireString ?? keyID
        description = json.wireMember("Description")?.wireString ?? ""
        keyManager = json.wireMember("KeyManager")?.wireString ?? ""
        keyState = json.wireMember("KeyState")?.wireString ?? ((json.wireMember("Enabled")?.wireBool ?? false) ? "Enabled" : "Disabled")
        keySpec = json.wireMember("KeySpec")?.wireString ?? json.wireMember("CustomerMasterKeySpec")?.wireString ?? ""
        keyUsage = json.wireMember("KeyUsage")?.wireString ?? ""
        isMultiRegion = json.wireMember("MultiRegion")?.wireBool ?? false
        aliases = []
    }
}

/// What the key picker offers besides the AWS owned key and the AWS managed key: the account's customer managed keys
/// DynamoDB can use, in the connection's region. When AWS refused the listing, `refusal` says so in AWS's words and the
/// picker takes a key ARN or alias typed in instead; DynamoDB still checks it.
public struct DynamoDBKMSKeyChoices: Hashable, Sendable {
    /// Keys DynamoDB can encrypt tables with, by name.
    public var customerKeys: [DynamoDBKMSKey]
    /// The AWS managed key's ARN (aws/dynamodb), when the account has it already; nil until a table first uses it.
    public var awsManagedKeyARN: String?
    /// Why the keys couldn't be listed, when they couldn't.
    public var refusal: String?
    /// More keys than PuggleDB describes in one go: type one that isn't listed.
    public var isPartial: Bool

    public init(customerKeys: [DynamoDBKMSKey] = [], awsManagedKeyARN: String? = nil, refusal: String? = nil, isPartial: Bool = false) {
        self.customerKeys = customerKeys
        self.awsManagedKeyARN = awsManagedKeyARN
        self.refusal = refusal
        self.isPartial = isPartial
    }

    /// The choice a table's key ARN is: the AWS managed key when it's aws/dynamodb's, else a customer managed key.
    public func encryptionKey(forKeyARN arn: String) -> DynamoDBEncryptionKey {
        if let awsManagedKeyARN, DynamoDBKMSKeys.keyID(of: awsManagedKeyARN) == DynamoDBKMSKeys.keyID(of: arn) { return .awsManaged }
        return .customerManaged(arn)
    }

    /// The listed key with that ARN, key ID or alias.
    public func key(_ reference: String) -> DynamoDBKMSKey? {
        let id = DynamoDBKMSKeys.keyID(of: reference)
        return customerKeys.first { $0.keyID == id || $0.arn == reference || $0.aliases.contains(reference) }
    }
}

/// The key picker's reads from AWS KMS (AWS JSON 1.1, `TrentService`): ListAliases for names, ListKeys for keys without
/// one, DescribeKey on each customer key to keep those DynamoDB can use. It never describes an AWS alias such as
/// alias/aws/dynamodb, because describing a predefined alias whose key doesn't exist yet makes the key.
public enum DynamoDBKMSKeys {
    /// The most keys described for one listing.
    public static let describeLimit = 100

    /// The customer managed keys DynamoDB can use, and the AWS managed key's ARN when it exists. A refused listing
    /// gives `refusal` instead of throwing; other errors throw.
    public static func choices(client: DynamoDBClient) async throws -> DynamoDBKMSKeyChoices {
        var aliases: [DynamoDBKMSAlias] = []
        do {
            var marker: String?
            repeat {
                let page = try await client.send(DynamoDBListKMSAliasesRequest(marker: marker))
                aliases += page.aliases
                marker = page.nextMarker
            } while marker != nil
        } catch let error as DynamoDBError where isRefusal(error) {
            return DynamoDBKMSKeyChoices(refusal: error.localizedDescription)
        }
        var keyIDs: [String] = []
        var listRefused = false
        do {
            var marker: String?
            repeat {
                let page = try await client.send(DynamoDBListKMSKeysRequest(marker: marker))
                keyIDs += page.keyIDs
                marker = page.nextMarker
            } while marker != nil
        } catch let error as DynamoDBError where isRefusal(error) {
            listRefused = true
        }
        return try await choices(aliases: aliases, keyIDs: keyIDs, listRefused: listRefused, client: client)
    }

    /// The choices from aliases and key IDs already listed: describes each key that isn't AWS's, up to `describeLimit`.
    static func choices(aliases: [DynamoDBKMSAlias], keyIDs: [String], listRefused: Bool, client: DynamoDBClient) async throws -> DynamoDBKMSKeyChoices {
        let awsKeyIDs = Set(aliases.filter(\.isAWS).compactMap(\.targetKeyID))
        let awsManaged = aliases.first { $0.name == "alias/aws/dynamodb" }
        var aliasesByKey: [String: [String]] = [:]
        for alias in aliases where !alias.isAWS {
            if let target = alias.targetKeyID { aliasesByKey[target, default: []].append(alias.name) }
        }
        var candidates: [String] = []
        for id in aliasesByKey.keys.sorted() + keyIDs where !awsKeyIDs.contains(id) && !candidates.contains(id) {
            candidates.append(id)
        }
        var keys: [DynamoDBKMSKey] = []
        var refusal: String?
        for id in candidates.prefix(describeLimit) {
            do {
                guard var key = try await client.send(DynamoDBDescribeKMSKeyRequest(keyID: id)) else { continue }
                key.aliases = (aliasesByKey[key.keyID] ?? []).sorted()
                if key.canEncryptTables { keys.append(key) }
            } catch let error as DynamoDBError where isRefusal(error) || error.code == "NotFoundException" {
                // A key the caller may not describe: offer it by its alias, as DynamoDB will check it anyway.
                if isRefusal(error), let names = aliasesByKey[id] {
                    refusal = refusal ?? error.localizedDescription
                    keys.append(DynamoDBKMSKey(keyID: id, arn: id, keyState: "", aliases: names.sorted()))
                }
            }
        }
        keys.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        var awsManagedARN: String?
        if let target = awsManaged?.targetKeyID, let aliasARN = awsManaged?.arn, let range = aliasARN.range(of: ":alias/") {
            awsManagedARN = aliasARN[..<range.lowerBound] + ":key/" + target
        }
        return DynamoDBKMSKeyChoices(customerKeys: keys, awsManagedKeyARN: awsManagedARN,
                                     refusal: refusal ?? (listRefused && keys.isEmpty ? "These AWS keys can’t list AWS KMS keys." : nil),
                                     isPartial: candidates.count > describeLimit || listRefused)
    }

    /// Whether the key a table uses is AWS managed ("AWS") or the account's own ("CUSTOMER"), by describing its ARN.
    /// Nil when AWS refuses to say.
    public static func keyManager(ofKeyARN arn: String, client: DynamoDBClient) async throws -> String? {
        do {
            return try await client.send(DynamoDBDescribeKMSKeyRequest(keyID: arn))?.keyManager
        } catch let error as DynamoDBError where isRefusal(error) || error.code == "NotFoundException" {
            return nil
        }
    }

    /// The key ID in a key ARN ("arn:aws:kms:…:key/<id>"); anything else as it is.
    public static func keyID(of reference: String) -> String {
        if reference.hasPrefix("arn:"), let range = reference.range(of: ":key/") { return String(reference[range.upperBound...]) }
        return reference
    }

    /// AWS refused the keys the call (as opposed to failing).
    static func isRefusal(_ error: DynamoDBError) -> Bool {
        ["AccessDeniedException", "AccessDenied", "UnauthorizedOperation"].contains(error.code)
    }
}

// MARK: Requests

/// A page of ListAliases.
public struct DynamoDBKMSAliasPage: Hashable, Sendable {
    public var aliases: [DynamoDBKMSAlias]
    /// Set while `Truncated` is true.
    public var nextMarker: String?
}

/// AWS KMS ListAliases: the account's aliases in the region, AWS's own among them.
public struct DynamoDBListKMSAliasesRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.kms
    public static let operation = "ListAliases"

    public var marker: String?
    /// 1 to 100.
    public var limit: Int

    public init(marker: String? = nil, limit: Int = 100) {
        self.marker = marker
        self.limit = limit
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("Limit", limit)
        object.set("Marker", marker)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBKMSAliasPage {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        let aliases = (json.wireMember("Aliases")?.wireArray ?? []).compactMap { entry -> DynamoDBKMSAlias? in
            guard let name = entry.wireMember("AliasName")?.wireString else { return nil }
            return DynamoDBKMSAlias(name: name, arn: entry.wireMember("AliasArn")?.wireString, targetKeyID: entry.wireMember("TargetKeyId")?.wireString)
        }
        let truncated = json.wireMember("Truncated")?.wireBool ?? false
        return DynamoDBKMSAliasPage(aliases: aliases, nextMarker: truncated ? json.wireMember("NextMarker")?.wireString : nil)
    }
}

/// A page of ListKeys: key IDs.
public struct DynamoDBKMSKeyPage: Hashable, Sendable {
    public var keyIDs: [String]
    public var nextMarker: String?
}

/// AWS KMS ListKeys: every key in the account and region, AWS managed ones too, by ID.
public struct DynamoDBListKMSKeysRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.kms
    public static let operation = "ListKeys"

    public var marker: String?
    /// 1 to 1,000.
    public var limit: Int

    public init(marker: String? = nil, limit: Int = 1000) {
        self.marker = marker
        self.limit = limit
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("Limit", limit)
        object.set("Marker", marker)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBKMSKeyPage {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        let ids = (json.wireMember("Keys")?.wireArray ?? []).compactMap { $0.wireMember("KeyId")?.wireString }
        let truncated = json.wireMember("Truncated")?.wireBool ?? false
        return DynamoDBKMSKeyPage(keyIDs: ids, nextMarker: truncated ? json.wireMember("NextMarker")?.wireString : nil)
    }
}

/// AWS KMS DescribeKey: one key's metadata, by key ID or ARN. Never give it an AWS alias: see `DynamoDBKMSKeys`.
public struct DynamoDBDescribeKMSKeyRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.kms
    public static let operation = "DescribeKey"

    public var keyID: String

    public init(keyID: String) {
        self.keyID = keyID
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        if keyID.hasPrefix("alias/aws/") || keyID.contains(":alias/aws/") {
            throw DynamoDBError(code: DynamoDBError.ownPrefix + "AWSAlias", message: "PuggleDB doesn’t describe AWS’s own alias \(keyID): that can make its key.",
                                service: Self.service, operation: Self.operation)
        }
        var object = DynamoDBWireObject()
        object.set("KeyId", keyID)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBKMSKey? {
        DynamoDBKMSKey(metadata: try DynamoDBWire.object(data, operation: operation, service: service).wireMember("KeyMetadata"))
    }
}
