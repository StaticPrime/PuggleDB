/// How the client uses the servers it found.
enum TopologyKind: Hashable, Sendable {
    /// One server alone, whatever it is: `directConnection=true`, or a single host without a
    /// replica set name.
    case single
    case replicaSet
    /// Routers (`mongos`) in front of a sharded cluster; any of them will do.
    case sharded
    case loadBalanced
}

/// What an operation needs from the server it runs on.
enum SelectionNeed: Hashable, Sendable {
    /// A read, which may go to a secondary when the read preference allows it.
    case read(ReadPreference)
    /// A write: the primary, and never a `$readPreference`.
    case write
    /// Any other command: the primary, like a write, but on a direct connection to a secondary it
    /// still carries `primaryPreferred`, so commands that only read work there.
    case command

    var isRead: Bool {
        if case .read = self { true } else { false }
    }
}

/// The server an operation runs on, and the `$readPreference` its command carries.
struct Selection: Sendable {
    var server: ServerDescription
    var readPreference: BSONDocument?
}

/// The servers the client found, as one snapshot. There's no background monitoring: discovery
/// runs when the session connects and again after a network or "not primary" error.
struct Topology: Sendable {
    /// Reads pick among the servers whose round trip is within this of the fastest one's.
    static let localThreshold = Duration.milliseconds(15)

    var kind: TopologyKind
    var setName: String?
    /// The servers that answered, by address.
    var servers: [ServerAddress: ServerDescription]
    /// Every member a replica set lists (arbiters included), or every router, in order: what the
    /// session's summary shows.
    var members: [ServerAddress]

    var primary: ServerDescription? {
        servers.values.first { $0.type == .rsPrimary }
    }

    /// The server for an operation, or nil when none is suitable right now (a replica set without
    /// a primary, say). `pick` chooses among servers equally close; it's random in the app.
    func select(
        _ need: SelectionNeed,
        pick: ([ServerDescription]) -> ServerDescription? = { $0.randomElement() }
    ) -> Selection? {
        switch kind {
        case .single:
            guard let server = servers.values.first else { return nil }
            // A direct connection to a member that isn't the primary needs a read preference that
            // lets it answer; the server's own type, not the profile's mode, decides.
            let needsPermission = server.type.isReplicaSetMember && server.type != .rsPrimary && need != .write
            return Selection(server: server, readPreference: needsPermission ? Self.readPreferenceDocument(.primaryPreferred) : nil)
        case .loadBalanced:
            guard let server = servers.values.first else { return nil }
            return Selection(server: server, readPreference: readPreferenceDocument(for: need))
        case .sharded:
            let routers = servers.values.filter { $0.type == .mongos }
            guard let server = pick(Self.nearest(routers)) else { return nil }
            return Selection(server: server, readPreference: readPreferenceDocument(for: need))
        case .replicaSet:
            let secondaries = servers.values.filter { $0.type == .rsSecondary }
            let server: ServerDescription?
            switch need {
            case .write, .command, .read(.primary):
                server = primary
            case .read(.primaryPreferred):
                server = primary ?? pick(Self.nearest(secondaries))
            case .read(.secondary):
                server = pick(Self.nearest(secondaries))
            case .read(.secondaryPreferred):
                server = pick(Self.nearest(secondaries)) ?? primary
            case .read(.nearest):
                server = pick(Self.nearest(secondaries + [primary].compactMap { $0 }))
            }
            guard let server else { return nil }
            return Selection(server: server, readPreference: readPreferenceDocument(for: need))
        }
    }

    /// The servers within `localThreshold` of the fastest round trip.
    static func nearest(_ candidates: [ServerDescription]) -> [ServerDescription] {
        guard let fastest = candidates.map(\.roundTripTime).min() else { return [] }
        return candidates.filter { $0.roundTripTime <= fastest + localThreshold }.sorted { $0.address < $1.address }
    }

    /// `$readPreference` for a read whose mode isn't primary; primary is the server's default.
    private func readPreferenceDocument(for need: SelectionNeed) -> BSONDocument? {
        guard case .read(let mode) = need, mode != .primary else { return nil }
        return Self.readPreferenceDocument(mode)
    }

    static func readPreferenceDocument(_ mode: ReadPreference) -> BSONDocument {
        ["mode": .string(mode.rawValue)]
    }

    /// Why no server suits `need`, in a sentence, for the error after the selection timeout.
    func unavailableReason(for need: SelectionNeed) -> String {
        let listed = members.isEmpty ? servers.keys.sorted() : members
        let found = listed.map { address in
            servers[address].map { "\(address) (\($0.type.displayName))" } ?? "\(address) (not reachable)"
        }.joined(separator: ", ")
        switch kind {
        case .replicaSet:
            let name = setName.map { "Replica set \($0)" } ?? "The replica set"
            switch need {
            case .read(.secondary):
                return "\(name) has no secondary that can take reads right now. Members: \(found)."
            case .read(let mode) where mode != .primary:
                return "\(name) has no member that can take reads right now. Members: \(found)."
            default:
                return "\(name) has no primary right now, so it can’t take this operation. Members: \(found). "
                    + "To read while there’s no primary, set Read Preference to Primary Preferred or Secondary Preferred."
            }
        case .sharded:
            return "None of the routers (mongos) is reachable: \(found)."
        case .single, .loadBalanced:
            return "The server isn’t reachable: \(found)."
        }
    }

    /// The summary the session shows.
    func summary(version: String, selected: ServerDescription?) -> ServerSummary {
        let topology: ServerSummary.Topology
        switch kind {
        case .replicaSet: topology = .replicaSet
        case .sharded: topology = .sharded
        case .loadBalanced: topology = .loadBalanced
        case .single:
            switch servers.values.first?.type {
            case .mongos?: topology = .sharded
            case .loadBalancer?: topology = .loadBalanced
            case let type? where type.isReplicaSetMember: topology = .replicaSet
            default: topology = .standalone
            }
        }
        let hosts = (members.isEmpty ? servers.keys.sorted() : members).map(\.description)
        let wireVersion = selected?.maxWireVersion ?? servers.values.map(\.maxWireVersion).max() ?? 0
        return ServerSummary(
            version: version,
            topology: topology,
            replicaSetName: setName ?? servers.values.first?.setName,
            hosts: hosts,
            primary: primary?.address.description,
            maxWireVersion: wireVersion
        )
    }
}
