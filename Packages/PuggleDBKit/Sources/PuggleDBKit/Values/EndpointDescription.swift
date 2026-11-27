extension Endpoint {
    /// The servers, as the Connection Manager's Server column and the tree's tooltips write them:
    /// "localhost:27017", "rs0-a.example.net:27017 +2", "cluster0.example.net (SRV)".
    public var hostsDescription: String {
        switch self {
        case .srv(let hostname):
            return hostname + " (SRV)"
        case .hosts(let hosts):
            guard let first = hosts.first else { return "" }
            let firstText = first.host.isEmpty ? "" : HostAddress(host: first.host, port: first.effectivePort).displayString
            return hosts.count > 1 ? "\(firstText) +\(hosts.count - 1)" : firstText
        }
    }

    /// Every server, one per line, for a tooltip.
    public var allHostsDescription: String {
        switch self {
        case .srv(let hostname): hostname + " (SRV)"
        case .hosts(let hosts): hosts.map { HostAddress(host: $0.host, port: $0.effectivePort).displayString }.joined(separator: "\n")
        }
    }
}
