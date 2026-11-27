/// A connection-string option PuggleDB keeps but doesn't act on ("Not supported"). The key
/// keeps its original spelling and the value is stored decoded.
public struct ConnectionOption: Hashable, Sendable, Codable {
    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }

    /// Option keys compare case-insensitively (connection-string spec: ASCII letters lowercased).
    public var normalizedKey: String { ConnectionOption.normalize(key) }

    public static func normalize(_ key: String) -> String {
        String(String.UnicodeScalarView(key.unicodeScalars.map { scalar in
            ("A"..."Z").contains(scalar) ? Unicode.Scalar(scalar.value + 32) ?? scalar : scalar
        }))
    }
}
