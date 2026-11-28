import Foundation

/// One row of a catalog query, read by column name: text, numbers, booleans ("t"/"f") and arrays in their text form.
struct PGCatalogRow {
    let values: [String: String?]

    init(columns: [PGColumn], row: PGRow) {
        var values: [String: String?] = [:]
        for (index, column) in columns.enumerated() where index < row.count {
            values[column.name] = row[index]
        }
        self.values = values
    }

    /// A column the query always returns, or a reply error naming it.
    func text(_ name: String) throws -> String {
        guard let value = values[name], let value else { throw DatabaseError.invalidReply(InvalidReplyError(field: name)) }
        return value
    }

    /// A column that may be NULL; empty text reads as nil too when `emptyIsNil`.
    func optional(_ name: String, emptyIsNil: Bool = false) -> String? {
        guard let value = values[name], let value else { return nil }
        return emptyIsNil && value.isEmpty ? nil : value
    }

    func bool(_ name: String) -> Bool {
        optional(name) == "t"
    }

    func int64(_ name: String) -> Int64? {
        optional(name).flatMap { Int64($0) }
    }

    func int(_ name: String) -> Int? {
        optional(name).flatMap { Int($0) }
    }

    func oid(_ name: String) -> UInt32? {
        optional(name).flatMap { UInt32($0) }
    }

    /// A `name[]` or `text[]` column's elements, NULLs left out; empty for NULL.
    func array(_ name: String) -> [String] {
        optional(name).flatMap { PGArrayText.elements($0) }?.compactMap { $0 } ?? []
    }
}

extension PGResult {
    /// The rows, each readable by column name.
    var catalogRows: [PGCatalogRow] {
        rows.map { PGCatalogRow(columns: columns, row: $0) }
    }
}

extension PGError {
    /// The error for an object that isn't there (any more), in the server's words' place: its SQLSTATE says which
    /// kind ("42P01" for a relation).
    static func missing(_ what: String, code: String = "42704") -> PGError {
        PGError(PGNotice(severity: "ERROR", code: code, message: what + " doesn’t exist (it may have been dropped or renamed)."))
    }
}
