/// Which servers of a replica set (or which routers' choice of shard members) answer reads.
/// Writes and other commands always go to the primary.
public enum ReadPreference: String, Hashable, Sendable, Codable, CaseIterable, Identifiable {
    /// The primary only. MongoDB's default.
    case primary
    /// The primary, or a secondary while there's no primary.
    case primaryPreferred
    /// Secondaries only.
    case secondary
    /// A secondary, or the primary while there's no secondary.
    case secondaryPreferred
    /// Whichever member answers fastest, primary or secondary.
    case nearest

    public var id: Self { self }

    /// Reads a connection string's `readPreference` value, in any case.
    public init?(connectionStringValue text: String) {
        let lowered = text.lowercased()
        guard let mode = Self.allCases.first(where: { $0.rawValue.lowercased() == lowered }) else { return nil }
        self = mode
    }

    /// The connection string's spelling, such as `secondaryPreferred`.
    public var connectionStringValue: String { rawValue }

    /// "Primary Preferred", for menus.
    public var displayName: String {
        switch self {
        case .primary: "Primary"
        case .primaryPreferred: "Primary Preferred"
        case .secondary: "Secondary"
        case .secondaryPreferred: "Secondary Preferred"
        case .nearest: "Nearest"
        }
    }
}
