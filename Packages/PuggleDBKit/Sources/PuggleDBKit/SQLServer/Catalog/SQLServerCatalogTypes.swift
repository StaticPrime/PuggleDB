import Foundation

/// SQL types as the catalog describes them (`sys.columns`, `sys.parameters`, `sys.types`) turned into the names T-SQL
/// writes and the categories PuggleDB’s shared code works with.
enum SQLServerCatalogTypes {
    /// The type as T-SQL writes it, from the catalog’s pieces: `nvarchar(40)` (lengths are in bytes, so `nchar` and
    /// `nvarchar` halve them), `varbinary(max)` for -1, `decimal(10,2)`, `datetime2(3)`, `vector(3)`. `timestamp` is
    /// written `rowversion`, its current name.
    static func name(_ type: String, maxLength: Int?, precision: Int?, scale: Int?, vectorDimensions: Int? = nil, vectorBaseType: String? = nil) -> String {
        let lower = type.lowercased()
        switch lower {
        case "char", "varchar", "binary", "varbinary":
            guard let maxLength else { return type }
            return type + (maxLength == -1 ? "(max)" : "(\(maxLength))")
        case "nchar", "nvarchar":
            guard let maxLength else { return type }
            return type + (maxLength == -1 ? "(max)" : "(\(maxLength / 2))")
        case "decimal", "numeric":
            guard let precision else { return type }
            return type + "(\(precision),\(scale ?? 0))"
        case "datetime2", "time", "datetimeoffset":
            guard let scale else { return type }
            return type + "(\(scale))"
        case "float":
            guard let precision, precision != 53, precision > 0 else { return type }
            return type + "(\(precision))"
        case "timestamp":
            return "rowversion"
        case "vector":
            let dimensions = vectorDimensions ?? maxLength.flatMap { $0 > 8 ? ($0 - 8) / 4 : nil }
            guard let dimensions else { return type }
            if let vectorBaseType, !vectorBaseType.isEmpty, vectorBaseType.lowercased() != "float32" {
                return type + "(\(dimensions), \(vectorBaseType.lowercased()))"
            }
            return type + "(\(dimensions))"
        default:
            return type
        }
    }

    /// How a type’s values behave, from the system type’s name (an alias type’s base type).
    static func category(_ systemType: String) -> RelationalValueCategory {
        switch systemType.lowercased() {
        case "bit": .boolean
        case "tinyint", "smallint", "int", "bigint": .integer
        case "decimal", "numeric": .decimal
        case "real", "float": .floatingPoint
        case "money", "smallmoney": .money
        case "char", "varchar", "nchar", "nvarchar", "text", "ntext", "sysname": .text
        case "binary", "varbinary", "image", "timestamp", "rowversion": .binary
        case "uniqueidentifier": .uuid
        case "date": .date
        case "time": .time
        case "datetime", "datetime2", "smalldatetime": .timestamp
        case "datetimeoffset": .timestampWithTimeZone
        case "xml": .xml
        case "json": .json
        case "vector": .vector
        case "geometry", "geography": .spatial
        case "hierarchyid": .hierarchy
        default: .other
        }
    }

    /// A column’s or parameter’s type from a catalog row’s columns: `type_name` (the user type’s name),
    /// `system_type_name` (its base type), `type_is_user_defined`, `type_is_assembly`, `type_schema`, `max_length`,
    /// `precision`, `scale` and, when present, `vector_dimensions` and `vector_base_type`. An alias type is described
    /// by its base type, which is what result sets and parameters carry; `userType` names the alias (or a CLR type),
    /// schema-qualified. A CLR type’s own name is as T-SQL reads it back, in brackets when it needs them. SQL Server 2025
    /// keeps vector on varbinary’s system type, so a vector is known by its own type name or its dimensions.
    static func columnType(_ row: SQLServerCatalogRow) -> (type: RelationalColumnType, userType: String?) {
        let userName = row.optional("type_name") ?? ""
        let isAssembly = row.bool("type_is_assembly")
        let isUserDefined = row.bool("type_is_user_defined")
        let isVector = row.int("vector_dimensions") != nil || (!isUserDefined && userName.lowercased() == "vector")
        let systemName = isVector ? "vector" : row.optional("system_type_name") ?? userName
        let schema = row.optional("type_schema") ?? "sys"
        let maxLength = row.int("max_length")
        let precision = row.int("precision")
        let scale = row.int("scale")
        if isAssembly {
            // geometry, geography and hierarchyid are CLR types too; they’re named like built-in types.
            guard isUserDefined else { return (RelationalColumnType(name: userName, category: category(userName)), nil) }
            let name = TSQLText.qualifiedName(RelationalObjectRef(database: "", schema: schema, name: userName))
            return (RelationalColumnType(name: name, category: .other), schema + "." + userName)
        }
        let base = self.name(systemName, maxLength: maxLength, precision: precision, scale: scale, vectorDimensions: row.int("vector_dimensions"),
                             vectorBaseType: row.optional("vector_base_type"))
        let isAlias = !userName.isEmpty && userName.lowercased() != systemName.lowercased()
        let alias = isAlias ? (isUserDefined ? schema + "." + userName : userName) : nil
        return (RelationalColumnType(name: base, category: category(systemName)), alias)
    }
}
