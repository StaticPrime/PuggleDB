import Foundation

// MARK: Another region

extension DynamoDBClient {
    /// Whether requests can go to another region of the same account: a connection to an AWS region (or a DAX cluster's
    /// region) can, since each region has its own endpoints. DynamoDB local has one region, and a custom endpoint is one
    /// region's.
    public var reachesOtherRegions: Bool {
        profile.deployment == .aws || profile.deployment == .dax
    }

    /// The same connection in another region of its partition: the same keys and transport (SSH tunnel, proxy), with
    /// requests signed for and sent to `region`'s endpoints. A global table's replicas, and their metrics, are read this
    /// way in their own regions. On a connection that can't reach other regions (`reachesOtherRegions`), or for the
    /// connection's own region, it's the client itself.
    public func inRegion(_ region: String) -> DynamoDBClient {
        let region = region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard reachesOtherRegions, !region.isEmpty, region != profile.effectiveRegion else { return self }
        var moved = profile
        moved.region = region
        // An account-based endpoint is the account's in every region; a FIPS endpoint only where the region has one.
        if moved.usesFIPS, !DynamoDBEndpoints.fipsRegions.contains(region) { moved.usesFIPS = false }
        var client = DynamoDBClient(profile: moved, credentials: credentials, transport: transport)
        client.retryPolicy = retryPolicy
        client.now = now
        client.sleep = sleep
        return client
    }
}

// MARK: Writing requests

extension RelationalJSONValue {
    /// A time as AWS's JSON protocols write it: seconds since 1970, a number (with milliseconds when it has them).
    static func epochSeconds(_ date: Date) -> RelationalJSONValue {
        let seconds = date.timeIntervalSince1970
        if seconds == seconds.rounded() { return .number(String(Int64(seconds))) }
        return .number(String(format: "%.3f", seconds))
    }

    /// An array of strings.
    static func strings(_ texts: [String]) -> RelationalJSONValue {
        .array(texts.map { .string($0) })
    }

    /// An object of the members given, in order, leaving out those given nil.
    static func members(_ pairs: [(String, RelationalJSONValue?)]) -> RelationalJSONValue {
        .object(pairs.compactMap { key, value in value.map { RelationalJSONMember(key: key, value: $0) } })
    }
}

// MARK: Reading replies

extension RelationalJSONValue {
    /// The member's text, or "" when it's missing.
    func wireText(_ key: String) -> String {
        wireMember(key)?.wireString ?? ""
    }

    /// The objects of an array member; empty when it's missing.
    func wireObjects(_ key: String) -> [RelationalJSONValue] {
        (wireMember(key)?.wireArray ?? []).filter { $0.wireMembers != nil }
    }
}

/// Sentences the Ops area's Kit code shares.
enum DynamoDBOpsWords {
    /// "1 replica", "3 replicas".
    static func count(_ number: Int, _ singular: String, _ plural: String? = nil) -> String {
        "\(number) " + (number == 1 ? singular : plural ?? singular + "s")
    }

    /// Names joined as people list them: "a", "a and b", "a, b and c".
    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }
}
