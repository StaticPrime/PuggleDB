import Foundation

/// How a grid of items (a PartiQL console's results) shows, sorts and checks its cells, whose text is
/// `DynamoDBItemColumns.cellText`: numbers compared by value without ever becoming a `Double`, so every digit DynamoDB
/// keeps is kept; binary data in base64; maps, lists and sets as compact JSON. A column's type is `columnType(_:)`'s,
/// which carries DynamoDB's type code as its `nativeID`.
public struct DynamoDBGridValues: RelationalValueSemantics {
    public init() {}

    /// The column type a grid gives an attribute's column: its type in words ("Number", "String or Number"), a category
    /// for its color and alignment, and DynamoDB's type codes as `nativeID` ("N", or "S|N" when its values had several
    /// types).
    public static func columnType(_ column: DynamoDBItemColumns.Column) -> RelationalColumnType {
        let category: RelationalValueCategory = switch column.type {
        case .number?: .decimal
        case .string?: .text
        case .bool?: .boolean
        case .binary?: .binary
        case .map?, .list?, .stringSet?, .numberSet?, .binarySet?: .json
        case .null?, nil: .other
        }
        return RelationalColumnType(name: column.typeName.isEmpty ? "Attribute" : column.typeName, category: category,
                                    nativeID: column.types.map(\.rawValue).joined(separator: "|"))
    }

    /// DynamoDB's type for a column typed by `columnType(_:)`; nil when its values had several types.
    public static func valueType(of type: RelationalColumnType) -> DynamoDBValueType? {
        DynamoDBValueType(rawValue: type.nativeID)
    }

    /// Every type a column typed by `columnType(_:)` had values of.
    public static func valueTypes(of type: RelationalColumnType) -> [DynamoDBValueType] {
        type.nativeID.split(separator: "|").compactMap { DynamoDBValueType(rawValue: String($0)) }
    }

    public func display(_ text: String, type: RelationalColumnType, limit: Int) -> String {
        var cut = Substring(text)
        var wasCut = false
        if limit > 0, let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex), end < text.endIndex {
            cut = text[..<end]
            wasCut = true
        }
        let shown = cut.contains(where: \.isNewline) ? String(cut.map { $0.isNewline ? "⏎" : $0 }) : String(cut)
        return wasCut ? shown + "…" : shown
    }

    /// Numbers by value (in a column of numbers, or both cells numbers in a mixed one), everything else by its text;
    /// cells without the attribute last.
    public func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case let (left?, right?):
            let valueType = Self.valueType(of: type)
            if valueType == .number || valueType == nil, let first = DynamoDBNumber(left), let second = DynamoDBNumber(right) {
                return first == second ? .orderedSame : (first < second ? .orderedAscending : .orderedDescending)
            }
            return left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
        }
    }

    /// A number must be one DynamoDB keeps; a set, map or list must read back as one. The console's grid isn't edited,
    /// so this only guards the value viewer.
    public func problem(with text: String, for type: RelationalColumnType) -> String? {
        guard let valueType = Self.valueType(of: type) else { return nil }
        if valueType == .number {
            guard let number = DynamoDBNumber(text.trimmingCharacters(in: .whitespaces)) else { return "“\(text)” isn’t a number." }
            return number.problem
        }
        guard DynamoDBItemColumns.value(fromCellText: text, type: valueType) != nil else {
            return "“\(text)” isn’t a \(valueType.displayName.lowercased())."
        }
        return nil
    }

    /// Maps, lists and sets laid out over several lines; everything else as it is.
    public func editingText(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "" }
        guard let valueType = Self.valueType(of: type), [.map, .list, .stringSet, .numberSet, .binarySet].contains(valueType),
              let value = try? DynamoDBPlainJSON.value(from: text) else { return text }
        return DynamoDBPlainJSON.text(value, pretty: true)
    }

    /// Base64, as binary cells show it.
    public func bytes(of text: String, type: RelationalColumnType) -> Data? {
        Data(base64Encoded: text)
    }

    public func text(ofBytes data: Data, type: RelationalColumnType) -> String {
        data.base64EncodedString()
    }

    // MARK: Writing rows back as PartiQL

    /// The value a cell's text stands for in a column of `type`. A column whose values had one type reads it back
    /// exactly (`DynamoDBItemColumns.value(fromCellText:type:)`); a column of several types takes the first of its types
    /// the text reads as, in the order numbers, Booleans, NULL, maps, lists, sets, strings, binary.
    public static func value(fromCellText text: String, type: RelationalColumnType) -> DynamoDBValue {
        if let valueType = valueType(of: type) {
            return DynamoDBItemColumns.value(fromCellText: text, type: valueType) ?? .string(text)
        }
        let types = Set(valueTypes(of: type))
        let order: [DynamoDBValueType] = [.number, .bool, .null, .map, .list, .numberSet, .stringSet, .binarySet, .string, .binary]
        for candidate in order where types.contains(candidate) {
            if let value = DynamoDBItemColumns.value(fromCellText: text, type: candidate) { return value }
        }
        return .string(text)
    }

    /// One PartiQL INSERT per row, into `table`: `INSERT INTO "orders" VALUE {'customerId': 'c-100', …};`, leaving out
    /// the attributes a row hasn't. A row with binary data, which PartiQL can only take as a parameter, is written as a
    /// comment saying so.
    public static func insertStatements(into table: String, columns: [RelationalColumn], rows: [RelationalRow]) -> [String] {
        rows.map { row in
            var attributes: [DynamoDBAttribute] = []
            for (index, column) in columns.enumerated() {
                guard row.indices.contains(index), let text = row[index] else { continue }
                attributes.append(DynamoDBAttribute(name: column.name, value: value(fromCellText: text, type: column.type)))
            }
            guard let item = DynamoDBPartiQLLiteral.text(DynamoDBItem(attributes)) else {
                return "-- An item with binary data can be inserted only with a ? parameter."
            }
            return "INSERT INTO \(DynamoDBPartiQLLiteral.name(table)) VALUE \(item);"
        }
    }
}
