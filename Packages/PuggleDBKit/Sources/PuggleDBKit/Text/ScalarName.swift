import Foundation

/// A name as PostgreSQL and MongoDB keep it: two names are the same only when their Unicode scalars are. Swift's own
/// `String` takes canonically equivalent texts (`é`, and `e` followed by U+0301) for one, though those servers keep both,
/// so a set or a dictionary of names keyed by `String` leaves one of them out, or takes it for the other. Sets and
/// dictionaries of their names are keyed by this instead.
public struct ScalarName: Hashable, Sendable, CustomStringConvertible {
    /// The name as written.
    public var text: String

    /// The name `text`, as written.
    public init(_ text: String) {
        self.text = text
    }

    /// Whether the two are one name, scalar by scalar.
    public static func == (lhs: ScalarName, rhs: ScalarName) -> Bool {
        same(lhs.text, rhs.text)
    }

    /// Hashes the name's scalars, as `==` compares them.
    public func hash(into hasher: inout Hasher) {
        Self.hash(text, into: &hasher)
    }

    /// The name as written.
    public var description: String { text }

    /// Whether two names are the same, scalar by scalar.
    public static func same(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    /// Feeds a name's scalars to a hasher, as `same` compares them: for a type of several names that's equal by `same`.
    public static func hash(_ text: String, into hasher: inout Hasher) {
        var count = 0
        for byte in text.utf8 {
            hasher.combine(byte)
            count += 1
        }
        hasher.combine(count)
    }

    /// Text in order, and of two that differ only in how an accent is written (which `<` leaves tied), the one with the
    /// smaller bytes first: a steady order for names and values that `same` tells apart, so statements written from them
    /// come in the same order each time.
    public static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        lhs < rhs || (lhs == rhs && lhs.utf8.lexicographicallyPrecedes(rhs.utf8))
    }
}

extension Sequence where Element == String {
    /// The names without repeats, in the order first given, told apart by their scalars.
    public func uniqueByScalars() -> [String] {
        var seen = Set<ScalarName>()
        return filter { seen.insert(ScalarName($0)).inserted }
    }

    /// Whether `name` is one of the names, scalar by scalar.
    public func containsByScalars(_ name: String) -> Bool {
        contains { ScalarName.same($0, name) }
    }
}

extension String {
    /// The name as a `ScalarName`, to read and to set: a picker of names chooses through it (`$state.database.scalarName`)
    /// with `ScalarName` tags, so that of two names that differ only in how an accent is written, each is a choice of its
    /// own, and the one chosen is set as it's written.
    public var scalarName: ScalarName {
        get { ScalarName(self) }
        set { self = newValue.text }
    }
}
