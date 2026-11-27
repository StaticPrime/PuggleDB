/// A BSON regular expression. Options are kept in alphabetical order, as the BSON spec
/// requires, so values read from degenerate BSON are written back canonically.
public struct BSONRegex: Sendable, Hashable {
    public let pattern: String
    public let options: String

    public init(pattern: String, options: String = "") {
        self.pattern = pattern
        self.options = String(options.sorted())
    }
}
