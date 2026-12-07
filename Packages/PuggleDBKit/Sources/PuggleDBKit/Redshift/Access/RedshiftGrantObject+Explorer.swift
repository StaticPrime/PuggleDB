import Foundation

extension RedshiftGrantObject {
    /// The object a node of Redshift's explorer tree (`RedshiftExplorerTree`) stands for, as the Privileges sheet shows
    /// it: a database, a schema, a table or view (or one of their columns, keys or folders), a function or a procedure.
    /// Nil for a node that isn't one (a folder of databases or of a schema's objects, the Cluster or Workgroup row) and
    /// for an external table or what's in one, whose privileges Lake Formation keeps.
    public init?(explorerNode node: RelationalExplorerNode) {
        switch node.target {
        case .routine(let routine)?:
            let type: RedshiftGrantObjectType = routine.kind == .procedure ? .procedure : .function
            self = .routine(type, RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name),
                            argumentTypes: Self.argumentTypes(routine.arguments))
            return
        case .schema(let database, let name)?:
            self = .schema(database: database, name: name)
            return
        case .other(let kind, let database, _, let name, _)? where kind.lowercased() == "database":
            self = .database(database ?? name)
            return
        case .object(let ref, let kind)?:
            guard let type = Self.type(of: kind) else { return nil }
            self = .relation(type, ref)
            return
        default:
            break
        }
        if let ref = node.object {
            // A column, key or folder of a table or view; nodes in an external schema keep the schema's origin.
            guard node.values["schemaOrigin"] != RedshiftObjectOrigin.external.rawValue,
                  node.values["redshiftKind"] != RedshiftObjectKind.externalTable.rawValue else { return nil }
            self = .relation(node.kind == RedshiftExplorerKind.view.rawValue || node.id.contains("/view:") ? .view : .table, ref)
            return
        }
        guard let database = node.database else { return nil }
        switch RedshiftExplorerKind(rawValue: node.kind) {
        case .database?: self = .database(database)
        case .schema?: self = .schema(database: database, name: node.values["schema"] ?? node.title)
        default: return nil
        }
    }

    /// The argument types that tell a function's or procedure's overloads apart, from its arguments as the catalog writes
    /// them ("days integer", "days IN integer", "numeric(10,2)"): names and modes taken out, and OUT arguments left out,
    /// as they aren't part of a stored procedure's identity (dg/r_DROP_PROCEDURE.html).
    public static func argumentTypes(_ arguments: String) -> String {
        var parts: [String] = []
        var current = ""
        var depth = 0
        for character in arguments {
            switch character {
            case "(": depth += 1
            case ")": depth -= 1
            case "," where depth == 0:
                parts.append(current)
                current = ""
                continue
            default: break
            }
            current.append(character)
        }
        parts.append(current)
        return parts.compactMap { part -> String? in
            var words = part.split(whereSeparator: \.isWhitespace).map(String.init)
            var mode = "in"
            if words.count > 1, let index = words.prefix(2).firstIndex(where: { modes.contains($0.lowercased()) }) {
                mode = words.remove(at: index).lowercased()
            }
            if words.count > 1, words[0].hasPrefix("\"") || typeWords.contains(baseWord(words[1])) { words.removeFirst() }
            guard mode != "out", !words.isEmpty else { return nil }
            return words.joined(separator: " ")
        }.joined(separator: ", ")
    }

    private static let modes: Set<String> = ["in", "out", "inout"]

    /// The words a Redshift type's name starts with, which an argument's name is told apart from.
    private static let typeWords: Set<String> = [
        "smallint", "int2", "integer", "int", "int4", "bigint", "int8", "decimal", "numeric", "real", "float4", "float8", "float", "double",
        "boolean", "bool", "char", "character", "nchar", "bpchar", "varchar", "nvarchar", "text", "date", "time", "timetz", "timestamp",
        "timestamptz", "interval", "geometry", "geography", "hllsketch", "super", "varbyte", "varbinary", "binary", "anyelement", "refcursor",
    ]

    /// A word without what follows its name in parentheses, in lower case: "varchar(10)" is "varchar".
    private static func baseWord(_ word: String) -> String {
        String(word.prefix { $0 != "(" }).lowercased()
    }

    /// The kind of grant object a table-like object is; nil for an external table.
    static func type(of kind: RelationalObjectKind) -> RedshiftGrantObjectType? {
        switch kind {
        case .table, .partitionedTable: .table
        case .view: .view
        case .materializedView: .materializedView
        case .externalTable, .foreignTable, .sequence, .synonym: nil
        }
    }
}
