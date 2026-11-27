import Foundation

/// Looks up the DNS records a `mongodb+srv://` connection needs. `SystemDNSResolver` asks the
/// Mac; tests pass answers of their own.
public protocol DNSResolver: Sendable {
    /// The SRV records named `name` (`_mongodb._tcp.<host>`), in the order DNS gave them. An empty
    /// array means there are none.
    func srvRecords(named name: String) async throws -> [SRVRecord]
    /// The TXT records named `name`, each one's strings joined into one. An empty array means
    /// there are none.
    func txtRecords(named name: String) async throws -> [String]
}

/// Resolves a seed list: the hosts from SRV records, and the options from the TXT record.
struct SeedListResolution: Sendable {
    var hosts: [HostAddress]
    var options: [ConnectionOption]

    /// The TXT record's `authSource`, which the profile's own overrides.
    var authSource: String? { SeedList.authSource(in: options) }

    /// The TXT record's `replicaSet`.
    var replicaSetName: String? {
        options.last { $0.normalizedKey == "replicaset" }?.value
    }

    /// The TXT record's `loadBalanced`.
    var isLoadBalanced: Bool {
        options.last { $0.normalizedKey == "loadbalanced" }?.value.lowercased() == "true"
    }

    /// Looks up both records for `hostname`, checks them against the seed list rules, and throws
    /// a `DatabaseError` saying what went wrong.
    static func resolve(_ hostname: String, with resolver: any DNSResolver) async throws -> SeedListResolution {
        let name = SeedList.srvQueryName(for: hostname)
        async let srvAnswer = resolver.srvRecords(named: name)
        async let txtAnswer = resolver.txtRecords(named: hostname)
        let records: [SRVRecord]
        let texts: [String]
        do {
            records = try await srvAnswer
        } catch {
            _ = try? await txtAnswer
            throw lookupError(error, what: "the SRV records of \(name)")
        }
        do {
            texts = try await txtAnswer
        } catch {
            throw lookupError(error, what: "the TXT record of \(hostname)")
        }
        do {
            return SeedListResolution(hosts: try SeedList.hosts(from: records, seed: hostname), options: try SeedList.options(fromTXT: texts))
        } catch {
            throw DatabaseError.configuration(message: error.localizedDescription)
        }
    }

    private static func lookupError(_ error: any Error, what: String) -> any Error {
        if error is CancellationError { return error }
        if let error = error as? DatabaseError { return error }
        return DatabaseError.connection(message: "Couldn’t look up \(what): \(error.localizedDescription)")
    }
}
