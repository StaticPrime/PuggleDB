import Foundation
import os

/// A test hook that sends connections for chosen host names to local addresses: the Aurora and Redshift stand-ins’ fake
/// endpoints in tests, and in debug builds the `-DBHostMap` launch argument’s. The MySQL transport and Amazon Redshift’s
/// (`RedshiftStreamOpener`) consult it.
///
/// While a map is set:
/// - a connection to a mapped name goes to its local address, but keeps the name it was given for TLS (the server name
///   it sends, and the name the certificate must carry) and for IAM signing;
/// - a connection to any other name under AWS’s domains (`….amazonaws.com`, `….amazonaws.com.cn`, `….api.aws`) is
///   refused with a sentence, so a test can never reach AWS.
///
/// Without a map (always, in release builds) nothing changes. A transport asks `refusal(for:)` first, then
/// `lookup(_:port:)` for where to connect.
public enum NetworkHostOverrides {
    /// Where a mapped name’s connections go.
    private struct Target: Hashable, Sendable {
        var host: String
        var port: Int
    }

    private static let map = OSAllocatedUnfairLock<[String: Target]?>(initialState: nil)

    /// The domains whose unmapped names are refused while a map is set.
    static let awsDomains = ["amazonaws.com", "amazonaws.com.cn", "api.aws"]

    /// Sets the map, replacing any set before: host names (any case) to the local address their connections go to. A
    /// port of 0 keeps the port each connection asks for.
    public static func set(_ map: [String: (host: String, port: Int)]) {
        var built: [String: Target] = [:]
        for (name, address) in map {
            built[normalized(name)] = Target(host: address.host, port: address.port)
        }
        let targets = built
        self.map.withLock { $0 = targets }
    }

    /// Removes the map: connections go where their names say again.
    public static func clear() {
        map.withLock { $0 = nil }
    }

    /// Whether a map is set.
    public static var isActive: Bool { map.withLock { $0 != nil } }

    /// Where a connection to `host:port` goes instead while a map is set and maps the name: its local address (with
    /// `port` when the map’s is 0). Nil to connect as usual.
    public static func lookup(_ host: String, port: Int) -> (host: String, port: Int)? {
        guard let target = map.withLock({ $0?[normalized(host)] }) else { return nil }
        return (target.host, target.port == 0 ? port : target.port)
    }

    /// The sentence that refuses a connection to `host` while a map is set and doesn’t map it, when the name is under
    /// one of AWS’s domains; nil otherwise, and always nil without a map.
    public static func refusal(for host: String) -> String? {
        let name = normalized(host)
        let isMapped: Bool? = map.withLock { map in map.map { $0[name] != nil } }
        guard let isMapped, !isMapped else { return nil }
        guard awsDomains.contains(where: { name == $0 || name.hasSuffix("." + $0) }) else { return nil }
        return "PuggleDB won’t connect to \(host): while test host names are mapped, it connects only to the names in the map, never to AWS itself."
    }

    /// The name in lower case without a final period, as names are matched.
    private static func normalized(_ host: String) -> String {
        var name = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        return name
    }
}
