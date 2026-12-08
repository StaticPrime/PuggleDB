import Foundation

/// A document path in a DynamoDB expression: a top-level attribute, then map keys after dots and list positions in
/// brackets, as in `Pictures.FrontView` or `ProductReviews.FiveStar[0]`.
///
/// Every name here is the attribute's real name, never an `#alias`: the parser looks aliases up, and the writer gives
/// every name an alias of its own, so a name with a dot, a dash, a space or a reserved word in it is still one name.
/// The first element is always a name.
///
/// DynamoDB allows at most 32 dereferences (dots and brackets) in one path
/// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Expressions.Attributes.html).
public struct DynamoDBAttributePath: Hashable, Sendable, CustomStringConvertible {
    /// One step of a path.
    public enum Element: Hashable, Sendable {
        /// A top-level attribute, or a key of the map before it.
        case name(String)
        /// A position in the list before it, counted from 0.
        case index(Int)
    }

    /// The most dereferences DynamoDB reads in one path.
    public static let maximumDereferences = 32

    /// The steps, the first one a name.
    public private(set) var elements: [Element]

    /// The top-level attribute `name`.
    public init(_ name: String) {
        elements = [.name(name)]
    }

    /// The top-level attribute `name`, then `rest`.
    public init(_ name: String, _ rest: [Element]) {
        elements = [.name(name)] + rest
    }

    /// A path from its steps, or nil when there are none or the first isn't a name.
    public init?(elements: [Element]) {
        guard case .name = elements.first else { return nil }
        self.elements = elements
    }

    /// The top-level attribute the path starts at.
    public var attributeName: String {
        guard case .name(let name) = elements[0] else { return "" }
        return name
    }

    /// Whether the path is a top-level attribute and nothing more.
    public var isTopLevel: Bool { elements.count == 1 }

    /// How many dots and brackets the path has.
    public var dereferenceCount: Int { elements.count - 1 }

    /// The path with the map key `name` added.
    public func appending(_ name: String) -> DynamoDBAttributePath {
        var path = self
        path.elements.append(.name(name))
        return path
    }

    /// The path with the list position `index` added.
    public func appending(index: Int) -> DynamoDBAttributePath {
        var path = self
        path.elements.append(.index(index))
        return path
    }

    /// Whether `other` starts with every step of this path (a path is a prefix of itself).
    public func isPrefix(of other: DynamoDBAttributePath) -> Bool {
        elements.count <= other.elements.count && zip(elements, other.elements).allSatisfy { $0 == $1 }
    }

    /// The path for people to read: names as they are, dots and brackets between them (`Pictures.FrontView`,
    /// `Tags[2]`). A name with a dot in it reads the same as two names, so this is for showing, never for sending.
    public var description: String {
        var text = ""
        for (offset, element) in elements.enumerated() {
            switch element {
            case .name(let name):
                if offset > 0 { text += "." }
                text += name
            case .index(let index):
                text += "[\(index)]"
            }
        }
        return text
    }

    /// The path as DynamoDB's messages show it: `[Pictures, FrontView]`, `[integrations, [1]]`.
    var messageForm: String {
        let parts = elements.map { element -> String in
            switch element {
            case .name(let name): name
            case .index(let index): "[\(index)]"
            }
        }
        return "[" + parts.joined(separator: ", ") + "]"
    }
}
