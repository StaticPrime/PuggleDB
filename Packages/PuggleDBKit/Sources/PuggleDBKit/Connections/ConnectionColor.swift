/// The nine colors a connection can be given, shown as a dot in the sidebar and a stripe on its
/// tabs. A connection stores the color's name ("green"), never its value, so the colors can be
/// retuned without changing saved connections.
public enum ConnectionColor: String, CaseIterable, Codable, Sendable, Identifiable {
    case red, orange, yellow, green, teal, blue, purple, pink, graphite

    /// New connections start green. Suggest `.red` when the user names a connection "prod…".
    public static let `default`: ConnectionColor = .green

    public var id: Self { self }

    /// Unknown or missing stored values fall back to graphite.
    public init(storedValue: String?) {
        self = storedValue.flatMap(ConnectionColor.init(rawValue:)) ?? .graphite
    }

    /// Decodes an unknown color name (one added by a newer version, say) as graphite instead of
    /// failing the whole connection.
    public init(from decoder: any Decoder) throws {
        self.init(storedValue: try decoder.singleValueContainer().decode(String.self))
    }

    /// Accessible name and tooltip ("Red", "Graphite").
    public var displayName: String { rawValue.capitalized }
}
