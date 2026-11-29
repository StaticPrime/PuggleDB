import AppKit
import PuggleDBKit
import UniformTypeIdentifiers

/// A column dragged toward a SQL query builder: from a results grid’s header or cell (a cell brings its value too), or
/// from the explorer’s column nodes.
///
/// It travels as a query part (`NSPasteboard.PasteboardType.queryPart`, the type the MongoDB builder takes), written
/// as a `QueryPartDrag` of kind `.field`, with the SQL details beside it: the value exactly as the server sent it (NULL
/// kept apart from an empty string), and the table and type it came from. Either builder reads it, and a SQL builder
/// reads a plain `QueryPartDrag.field(name, value: nil)` as a column too. Text editors get the column’s name, or for a
/// cell a condition on it (`status = 'shipped'`), written by the grid’s dialect.
nonisolated struct RelationalColumnDrag: Codable, Equatable, Sendable {
    /// `QueryPartDrag`’s kind: always “field”.
    var kind: String
    /// The column’s name.
    var field: String?
    /// The value as `QueryPartDrag` carries one (canonical Extended JSON of `{ v: … }`), for the MongoDB builder.
    var valueJSON: String?
    /// Whether a value came with it (from a cell), and the value: its text, nil for NULL.
    var hasValue: Bool?
    var value: String?
    /// The table it came from, and the column’s type, when known.
    var table: RelationalObjectRef?
    var typeName: String?

    /// A column without a value: a header, or an explorer’s column node.
    init(column: String, table: RelationalObjectRef? = nil, typeName: String? = nil) {
        kind = "field"
        field = column
        hasValue = false
        self.table = table
        self.typeName = typeName
    }

    /// A cell: the column and its value (`.some(nil)` for NULL).
    init(column: String, value: String??, table: RelationalObjectRef? = nil, typeName: String? = nil) {
        self.init(column: column, table: table, typeName: typeName)
        if let value {
            hasValue = true
            self.value = value
            valueJSON = ExtendedJSON.canonicalString(["v": value.map(BSONValue.string) ?? .null])
        }
    }

    /// The column’s name.
    var column: String { field ?? "" }

    /// The value a cell brought: nil without one, `.some(nil)` for NULL. A plain `QueryPartDrag` (from a MongoDB
    /// window) brings its value as text.
    var cellValue: String?? {
        if let hasValue { return hasValue ? .some(value) : nil }
        guard let valueJSON, let document = try? ExtendedJSON.parseStoredDocument(valueJSON), let bson = document["v"] else { return nil }
        switch bson {
        case .null, .undefined: return .some(nil)
        case .string(let text): return .some(text)
        case .bool(let flag): return .some(flag ? "true" : "false")
        case .int32(let number): return .some(String(number))
        case .int64(let number): return .some(String(number))
        case .double(let number): return .some(String(number))
        case .decimal128(let number): return .some(number.description)
        default: return .some(bson.cellText(limit: 0))
        }
    }

    var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    init?(data: Data) {
        guard let decoded = try? JSONDecoder().decode(RelationalColumnDrag.self, from: data), decoded.kind == "field",
              let field = decoded.field, !field.isEmpty else { return nil }
        self = decoded
    }

    /// What a text editor gets: the column’s name, or a cell’s condition (`status = 'shipped'`, `note IS NULL`), quoted
    /// as `syntax` quotes (standard SQL without one).
    func text(using syntax: (any RelationalSyntax)?) -> String {
        let name = syntax?.quoteIdentifier(column) ?? column
        guard let cellValue else { return name }
        guard let value = cellValue else { return name + " IS NULL" }
        return name + " = " + (syntax?.stringLiteral(value) ?? "'" + value.replacingOccurrences(of: "'", with: "''") + "'")
    }

    /// A pasteboard item carrying the drag, and its text for other apps.
    func pasteboardItem(using syntax: (any RelationalSyntax)?) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(data, forType: .queryPart)
        item.setString(text(using: syntax), forType: .string)
        return item
    }
}
