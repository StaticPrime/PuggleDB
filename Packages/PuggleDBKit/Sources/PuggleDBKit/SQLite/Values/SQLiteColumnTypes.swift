import Foundation

/// A table column's type in the shared model, as the catalog gives it: the declared type as written, its affinity in
/// `nativeID` and a category, the same as a result's columns get (`SQLiteValueModel.columnType(declared:)`), except that a
/// STRICT table's ANY column keeps values as they're given (no affinity: `BLOB`, category `.other`).
enum SQLiteColumnTypes {
    static func type(declared: String, isStrict: Bool) -> RelationalColumnType {
        if isStrict, declared.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("ANY") == .orderedSame {
            return RelationalColumnType(name: declared, category: .other, nativeID: SQLiteValueModel.Affinity.blob.rawValue)
        }
        return SQLiteValueModel.columnType(declared: declared)
    }

    /// The affinity a type's values get (`nativeID`, else from its name).
    static func affinity(of type: RelationalColumnType) -> SQLiteValueModel.Affinity? {
        if let affinity = SQLiteValueModel.Affinity(rawValue: type.nativeID) { return affinity }
        return type.name.isEmpty ? nil : SQLiteValueModel.Affinity(declaredType: type.name)
    }
}
