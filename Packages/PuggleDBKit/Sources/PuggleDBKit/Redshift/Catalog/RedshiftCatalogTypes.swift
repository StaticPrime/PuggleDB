import Foundation

/// A column's type as the catalog writes it, made into the shared model's type: SHOW COLUMNS gives the bare name
/// ("character varying", "numeric") with the length, precision and scale beside it; `format_type` and
/// `pg_get_late_binding_view_cols` give the whole name ("character varying(256)", "numeric(8,2)").
enum RedshiftCatalogTypes {
    /// The type with its length, precision or scale in its name: "character varying(256)", "numeric(18,2)",
    /// "character(1)", "varbyte(64)". A name that already has them is kept as it is.
    static func type(name: String, length: Int? = nil, precision: Int? = nil, scale: Int? = nil) -> RelationalColumnType {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var full = trimmed
        if !trimmed.contains("(") {
            switch RedshiftLiterals.baseTypeName(trimmed) {
            case "character varying", "varchar", "character", "char", "bpchar", "nvarchar", "nchar", "varbyte", "varbinary", "binary varying":
                if let length, length > 0 { full = trimmed + "(\(length))" }
            case "numeric", "decimal":
                if let precision, precision > 0 { full = trimmed + "(\(precision),\(scale ?? 0))" }
            default:
                break
            }
        }
        return RelationalColumnType(name: full, category: category(of: full))
    }

    /// How a type's values behave, by its name.
    static func category(of name: String) -> RelationalValueCategory {
        let base = RedshiftLiterals.baseTypeName(name)
        switch base {
        case "smallint", "int2", "integer", "int", "int4", "bigint", "int8":
            return .integer
        case "numeric", "decimal":
            return .decimal
        case "real", "float4", "double precision", "float8", "float":
            return .floatingPoint
        case "boolean", "bool":
            return .boolean
        case "character varying", "varchar", "character", "char", "bpchar", "nvarchar", "nchar", "text", "name":
            return .text
        case "date":
            return .date
        case "time", "time without time zone", "time with time zone", "timetz":
            return .time
        case "timestamp", "timestamp without time zone":
            return .timestamp
        case "timestamp with time zone", "timestamptz":
            return .timestampWithTimeZone
        case "super":
            return .json
        case "varbyte", "varbinary", "binary varying":
            return .binary
        case "geometry", "geography":
            return .spatial
        default:
            return base.hasPrefix("interval") ? .interval : .other
        }
    }
}
