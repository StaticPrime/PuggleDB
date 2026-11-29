import Foundation

// MARK: Paths

/// Where a value is in a JSON document: the members and items leading to it from the root. It’s written as JSONPath
/// (`$.store["book list"][0]`) for JSON 2.0 and later, or as a legacy path (`.store["book list"][0]`) for JSON 1.
public struct RedisJSONPath: Hashable, Sendable, CustomStringConvertible {
    /// One step down: an object’s member or an array’s item.
    public enum Component: Hashable, Sendable {
        /// An object’s member, by name.
        case member(String)
        /// An array’s item, by index from 0.
        case index(Int)
    }

    /// The steps from the root, in order; none for the root.
    public var components: [Component]

    /// A path from its steps: by default, the root.
    public init(_ components: [Component] = []) {
        self.components = components
    }

    /// The whole document.
    public static let root = RedisJSONPath()

    /// Whether it’s the whole document.
    public var isRoot: Bool { components.isEmpty }

    /// The path of the value that holds this one; nil for the root.
    public var parent: RedisJSONPath? {
        isRoot ? nil : RedisJSONPath(Array(components.dropLast()))
    }

    /// The member or item this path ends with; nil for the root.
    public var last: Component? { components.last }

    /// The path of a member of the object at this path.
    public func appending(member name: String) -> RedisJSONPath {
        RedisJSONPath(components + [.member(name)])
    }

    /// The path of an item of the array at this path.
    public func appending(index: Int) -> RedisJSONPath {
        RedisJSONPath(components + [.index(index)])
    }

    /// The path written in a syntax. A member whose name is a plain identifier (letters, digits and underscores, not
    /// starting with a digit) is written `.name`; any other name in brackets and double quotes, with `\` and `"`
    /// escaped by a backslash and every other character as it is, since the server reads no other escapes there:
    /// `$["a.b"]`, `$["say \"hi\""]`. A legacy path starts with `.` only before a `.name`, or for the root.
    public func text(_ syntax: RedisJSONPathSyntax) -> String {
        var output = syntax == .jsonPath ? "$" : ""
        for component in components {
            switch component {
            case .member(let name):
                if Self.isIdentifier(name) {
                    output += "." + name
                } else {
                    output += "[\"" + name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"]"
                }
            case .index(let index):
                output += "[\(index)]"
            }
        }
        return output.isEmpty ? "." : output
    }

    /// The path as JSONPath.
    public var description: String { text(.jsonPath) }

    /// Whether a name can follow a dot.
    static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first.isASCII, first == "_" || first.properties.isAlphabetic else { return false }
        return name.unicodeScalars.allSatisfy { $0.isASCII && ($0 == "_" || $0.properties.isAlphabetic || ("0"..."9").contains($0)) }
    }
}

/// How paths are written to the server.
public enum RedisJSONPathSyntax: String, Hashable, Sendable {
    /// JSONPath (`$…`), which JSON 2.0 and later read. Replies to it list every match, in an array.
    case jsonPath
    /// Legacy paths (`.…`), which every version reads. Replies to them are the one value.
    case legacy

    /// JSONPath when the server’s JSON is 2.0 or later; legacy paths when it’s older, or its version isn’t known
    /// (every version reads them).
    public init(server: RedisServerInfo) {
        if let version = server.capabilities.jsonVersion, version >= RedisVersion(2) {
            self = .jsonPath
        } else {
            self = .legacy
        }
    }
}

// MARK: Lazy loading

/// A member or item of a container, loaded one level at a time: its type, its length when it has one, and its value
/// when it’s a scalar.
public struct RedisJSONDocumentChild: Hashable, Sendable, Identifiable {
    /// Where the child is.
    public var path: RedisJSONPath
    /// The child’s type.
    public var type: RedisJSONDocumentType
    /// Members of an object, items of an array, characters of a string; nil for numbers, booleans and null.
    public var length: Int?
    /// The value of a scalar; nil for objects and arrays, whose contents load when they’re expanded.
    public var value: RedisJSONDocumentValue?

    /// The path, which identifies the child in the tree.
    public var id: RedisJSONPath { path }

    /// A child from its parts.
    public init(path: RedisJSONPath, type: RedisJSONDocumentType, length: Int? = nil, value: RedisJSONDocumentValue? = nil) {
        self.path = path
        self.type = type
        self.length = length
        self.value = value
    }

    /// The member’s name, for a child of an object.
    public var name: String? {
        if case .member(let name) = path.last { name } else { nil }
    }

    /// The item’s index, for a child of an array.
    public var index: Int? {
        if case .index(let index) = path.last { index } else { nil }
    }
}

/// One level of a container: its children, or the range of them asked for.
public struct RedisJSONDocumentLevel: Hashable, Sendable {
    /// Where the container is.
    public var path: RedisJSONPath
    /// `object` or `array`.
    public var type: RedisJSONDocumentType
    /// How many members or items the container has in all.
    public var childCount: Int
    /// The children loaded, in order: all of them, or the range asked for.
    public var children: [RedisJSONDocumentChild]

    /// A level from its parts.
    public init(path: RedisJSONPath, type: RedisJSONDocumentType, childCount: Int, children: [RedisJSONDocumentChild]) {
        self.path = path
        self.type = type
        self.childCount = childCount
        self.children = children
    }
}

/// What opening a value loaded: all of it, or, for a big container, one level.
public enum RedisJSONDocumentContent: Hashable, Sendable {
    /// The whole value.
    case whole(RedisJSONDocumentValue)
    /// One level of a container too big to load at once; each child container loads when it’s expanded.
    case level(RedisJSONDocumentLevel)
}

/// When `JSON.SET` writes.
public enum RedisJSONDocumentCondition: Hashable, Sendable {
    /// Always.
    case always
    /// Only when nothing is at the path yet (`NX`).
    case ifMissing
    /// Only when something is at the path already (`XX`).
    case ifExisting
}

/// What deleting at a path did.
public struct RedisJSONDocumentRemoval: Hashable, Sendable {
    /// How many values were deleted.
    public var removed: Int
    /// Whether the key is gone: deleting at the root deletes the whole key.
    public var keyDeleted: Bool

    /// What deleting did, from its parts.
    public init(removed: Int, keyDeleted: Bool) {
        self.removed = removed
        self.keyDeleted = keyDeleted
    }
}

/// What making a JSON key did.
public struct RedisJSONDocumentCreation: Hashable, Sendable {
    /// Why the time to live couldn’t be set, when it couldn’t: the key was made without one.
    public var expiryError: RedisError?

    /// What making the key did.
    public init(expiryError: RedisError? = nil) {
        self.expiryError = expiryError
    }
}

// MARK: Errors

/// Why reading or editing a JSON document couldn’t go ahead.
public enum RedisJSONDocumentError: Error, Hashable, Sendable, LocalizedError {
    /// Text that isn’t JSON: why, and where (a character position counted from 1).
    case invalidJSON(reason: String, position: Int)
    /// The server has no JSON module.
    case unavailable
    /// Nothing is at the path (or the key doesn’t exist).
    case notFound(RedisJSONPath)
    /// The value at the path isn’t of a type the edit needs.
    case wrongType(RedisJSONPath, expected: RedisJSONDocumentType)
    /// The key exists already, so it can’t be made.
    case keyExists(RedisKey)
    /// An object already has a member of that name.
    case memberExists(String)
    /// A number to add that isn’t a number.
    case invalidNumber(String)
    /// The time to live isn’t one Redis takes.
    case invalidTTL(String)

    /// The reason as a sentence, with advice where there is some.
    public var errorDescription: String? {
        switch self {
        case .invalidJSON(let reason, let position): "This isn’t valid JSON: \(reason) (at character \(position))."
        case .unavailable: "This server doesn’t have JSON documents. They need Redis 8, or the JSON module loaded on an older server."
        case .notFound(let path): "Nothing is at \(path.isRoot ? "the root" : path.description). It may have been changed elsewhere; refresh the key."
        case .wrongType(let path, let expected): "The value at \(path.isRoot ? "the root" : path.description) isn’t \(expected == .array || expected == .object ? "an" : "a") \(expected.rawValue)."
        case .keyExists(let key): "The key “\(key.text)” exists already. Choose another name."
        case .memberExists(let name): "The object already has a member named “\(name)”."
        case .invalidNumber(let text): "“\(text)” isn’t a number."
        case .invalidTTL(let reason): reason
        }
    }
}
