/// Where a profile connects: a host list, or a DNS seed list resolved at connect time.
public enum Endpoint: Hashable, Sendable {
    /// One or more `host[:port]` seeds (`mongodb://`).
    case hosts([HostAddress])
    /// A DNS seed list (`mongodb+srv://`): one hostname, no port.
    case srv(hostname: String)

    public var isSRV: Bool {
        if case .srv = self { true } else { false }
    }
}

/// One `host[:port]` seed. IPv6 literals are stored without their brackets.
public struct HostAddress: Hashable, Sendable, Codable {
    public static let defaultPort = 27017

    public var host: String
    /// Nil means `defaultPort`, and the connection string leaves it out.
    public var port: Int?

    public init(host: String, port: Int? = nil) {
        self.host = host
        self.port = port
    }

    public var effectivePort: Int { port ?? Self.defaultPort }

    /// `host:port` as a connection string writes it, with IPv6 literals bracketed.
    public var displayString: String {
        let hostText = host.contains(":") ? "[\(host)]" : host
        return port.map { "\(hostText):\($0)" } ?? hostText
    }
}

// MARK: Codable

/// Stored as `{"hosts": [...]}` or `{"srv": "cluster0.example.net"}`, readable in the payload.
extension Endpoint: Codable {
    private enum CodingKeys: String, CodingKey {
        case hosts, srv
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let hostname = try container.decodeIfPresent(String.self, forKey: .srv) {
            self = .srv(hostname: hostname)
        } else {
            self = .hosts(try container.decode([HostAddress].self, forKey: .hosts))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hosts(let hosts): try container.encode(hosts, forKey: .hosts)
        case .srv(let hostname): try container.encode(hostname, forKey: .srv)
        }
    }
}

extension HostAddress {
    /// Reads `host:port` as servers write it (`hello`'s `primary` and `hosts`), with IPv6
    /// literals bracketed. Nil when it isn't a valid host and optional port.
    public init?(hostPort text: String) {
        let host: Substring
        let port: Substring?
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            host = text[text.index(after: text.startIndex)..<close]
            let rest = text[text.index(after: close)...]
            guard rest.isEmpty || rest.first == ":" else { return nil }
            port = rest.isEmpty ? nil : rest.dropFirst()
        } else {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2, let first = parts.first else { return nil }
            host = first
            port = parts.count == 2 ? parts[1] : nil
        }
        guard !host.isEmpty else { return nil }
        if let port {
            guard let number = Int(decimalDigits: port), (1...65_535).contains(number) else { return nil }
            self.init(host: String(host), port: number)
        } else {
            self.init(host: String(host))
        }
    }
}

extension Endpoint {
    /// A new connection's name until the person types one of their own.
    /// The first host with its port, as in `localhost:27017` (IPv6 bracketed), or the SRV hostname.
    /// Empty while that host is blank, so a half-filled form never names itself ":27017".
    public var suggestedConnectionName: String {
        switch self {
        case .srv(let hostname):
            return hostname
        case .hosts(let hosts):
            guard let first = hosts.first, !first.host.isEmpty else { return "" }
            let host = first.host.contains(":") ? "[\(first.host)]" : first.host
            return "\(host):\(first.effectivePort)"
        }
    }
}
