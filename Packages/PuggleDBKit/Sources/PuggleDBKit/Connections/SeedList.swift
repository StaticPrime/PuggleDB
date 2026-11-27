/// One DNS SRV answer.
public struct SRVRecord: Hashable, Sendable {
    public var target: String
    public var port: Int
    public var priority: Int
    public var weight: Int

    public init(target: String, port: Int, priority: Int = 0, weight: Int = 0) {
        self.target = target
        self.port = port
        self.priority = priority
        self.weight = weight
    }
}

/// The rules of MongoDB's Initial DNS Seedlist Discovery spec, as pure functions. The
/// `DNSResolver` port does the lookups; these decide what the answers mean.
public enum SeedList {
    /// The only options a seed list's TXT record may set.
    private static let allowedTXTOptions: Set<String> = ["authsource", "replicaset", "loadbalanced"]

    /// `_mongodb._tcp.<hostname>`, the name to query for SRV records.
    public static func srvQueryName(for hostname: String) -> String {
        "_mongodb._tcp." + hostname
    }

    /// The hosts to connect to. Every target must sit inside the seed's domain: for a hostname
    /// with three or more labels, its parent domain; for a shorter one, the hostname itself plus
    /// at least one more label. This stops a spoofed record from sending credentials elsewhere.
    public static func hosts(from records: [SRVRecord], seed hostname: String) throws(ConnectionStringError) -> [HostAddress] {
        guard !records.isEmpty else { throw .noSRVRecords(srvQueryName(for: hostname)) }
        let seed = normalized(hostname)
        let labels = seed.split(separator: ".")
        let domain = labels.count >= 3 ? labels.dropFirst().joined(separator: ".") : seed
        return try records.map { record throws(ConnectionStringError) in
            let target = normalized(record.target)
            guard target.hasSuffix("." + domain) else { throw .srvHostOutsideDomain(host: target, domain: domain) }
            return HostAddress(host: target, port: record.port)
        }
    }

    /// The options in the seed's TXT record. At most one record is allowed, and it may only set
    /// `authSource`, `replicaSet` and `loadBalanced`.
    public static func options(fromTXT records: [String]) throws(ConnectionStringError) -> [ConnectionOption] {
        guard records.count <= 1 else { throw .multipleTXTRecords }
        guard let record = records.first else { return [] }
        var options: [ConnectionOption] = []
        for pair in record.split(separator: "&") {
            guard let equals = pair.firstIndex(of: "=") else { throw .incompleteOption(String(pair)) }
            guard let key = PercentEncoding.decode(pair[..<equals]), let value = PercentEncoding.decode(pair[pair.index(after: equals)...]) else {
                throw .invalidPercentEncoding(part: "TXT record")
            }
            guard allowedTXTOptions.contains(ConnectionOption.normalize(key)) else { throw .unsupportedTXTOption(key) }
            options.append(ConnectionOption(key: key, value: value))
        }
        return options
    }

    /// The TXT record's `authSource`, which the profile's own `authSource` overrides.
    public static func authSource(in options: [ConnectionOption]) -> String? {
        options.last { $0.normalizedKey == "authsource" }?.value
    }

    /// DNS names compare case-insensitively and may end with the root's dot.
    private static func normalized(_ name: String) -> String {
        let lowered = name.lowercased()
        return lowered.hasSuffix(".") ? String(lowered.dropLast()) : lowered
    }
}
