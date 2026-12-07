import Foundation

/// A place in a Snowflake stage, as LIST, REMOVE, COPY, PUT and GET name it: the stage (the user's own `@~`, a table's
/// `@DB.S.%TABLE`, or a named one, internal or external) and a path in it.
///
/// Paths are relative to the stage, without a leading slash: "" is its top, a folder ends with "/" (`2024/01/`), and
/// anything else is a file (`2024/01/orders.csv.gz`). Stages have no real folders: a folder is the files whose paths
/// start with it.
public struct SnowflakeStageLocation: Hashable, Sendable {
    /// Which stage.
    public enum Stage: Hashable, Sendable {
        /// The signed-in user's own stage, `@~`.
        case user
        /// A table's own stage, `@DB.S.%TABLE`.
        case table(RelationalObjectRef)
        /// A stage made with CREATE STAGE, internal or external: `@DB.S.STAGE`.
        case named(RelationalObjectRef)

        /// The stage's object (a named stage's, or the table a table stage belongs to); nil for the user's stage.
        public var object: RelationalObjectRef? {
            switch self {
            case .user: nil
            case .table(let ref), .named(let ref): ref
            }
        }
    }

    public var stage: Stage
    /// The path in the stage: "" for its top, a folder ending with "/", or a file.
    public var path: String

    public init(_ stage: Stage, path: String = "") {
        self.stage = stage
        self.path = Self.normalized(path)
    }

    /// The top of a named stage.
    public static func named(_ ref: RelationalObjectRef) -> SnowflakeStageLocation {
        SnowflakeStageLocation(.named(ref))
    }

    // MARK: SQL

    /// The stage as SQL names it, without a path: `@~`, `@SHOP.PUBLIC.%ORDERS`, `@SHOP.PUBLIC.RAW` (names quoted where
    /// Snowflake needs it: `@SHOP.PUBLIC."raw files"`).
    public var stageReference: String {
        switch stage {
        case .user:
            "@~"
        case .table(let ref):
            "@" + SnowflakeNames.qualified([ref.database, ref.schema]) + (ref.database.isEmpty && ref.schema.isEmpty ? "" : ".") + "%"
                + SnowflakeNames.quoted(ref.name)
        case .named(let ref):
            "@" + SnowflakeNames.qualified(ref)
        }
    }

    /// The location as a statement writes it: `@SHOP.PUBLIC.RAW/2024/01/`. A path with characters a bare location can't
    /// hold (a space, a quote, `=`) puts the whole location in single quotes, as Snowflake allows:
    /// `'@SHOP.PUBLIC.RAW/my files/'`.
    public var sql: String {
        let text = path.isEmpty ? stageReference : stageReference + "/" + path
        return path.unicodeScalars.allSatisfy(Self.isBarePathScalar) ? text : SnowflakeNames.literal(text)
    }

    /// What the browser calls it: "@~", "@%ORDERS", "@RAW", with the path after a slash ("@RAW/2024/").
    public var displayName: String {
        let name: String = switch stage {
        case .user: "@~"
        case .table(let ref): "@%" + ref.name
        case .named(let ref): "@" + ref.name
        }
        return path.isEmpty ? name : name + "/" + path
    }

    // MARK: Paths

    /// It's the stage's top or a folder in it.
    public var isFolder: Bool { path.isEmpty || path.hasSuffix("/") }

    /// The last part of the path: a file's name, or a folder's (without its slash); "" at the top.
    public var name: String {
        var trimmed = Substring(path)
        if trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
        return trimmed.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
    }

    /// The folder it's in; nil at the stage's top.
    public var parent: SnowflakeStageLocation? {
        guard !path.isEmpty else { return nil }
        var trimmed = Substring(path)
        if trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
        guard let slash = trimmed.lastIndex(of: "/") else { return SnowflakeStageLocation(stage) }
        return SnowflakeStageLocation(stage, path: String(trimmed[...slash]))
    }

    /// A folder's or the top's child: `name` (a file, or with `isFolder` a folder).
    public func appending(_ name: String, isFolder: Bool) -> SnowflakeStageLocation {
        let base = self.isFolder ? path : (parent?.path ?? "")
        let child = name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return SnowflakeStageLocation(stage, path: base + child + (isFolder ? "/" : ""))
    }

    /// The same stage at another path.
    public func at(_ path: String) -> SnowflakeStageLocation {
        SnowflakeStageLocation(stage, path: path)
    }

    /// The folders from the top down to this one (or to the file's folder): the top first.
    public var folderChain: [SnowflakeStageLocation] {
        var chain: [SnowflakeStageLocation] = []
        var current: SnowflakeStageLocation? = isFolder ? self : parent
        while let location = current {
            chain.insert(location, at: 0)
            current = location.parent
        }
        return chain
    }

    /// A path without a leading slash, and without empty parts (`a//b` is `a/b`); a trailing slash is kept.
    static func normalized(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return "" }
        return parts.joined(separator: "/") + (path.hasSuffix("/") ? "/" : "")
    }

    /// Characters a location may hold without quotes: letters, digits and `_ . - /`.
    private static func isBarePathScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "_", ".", "-", "/": true
        default: false
        }
    }
}
