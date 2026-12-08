import Foundation

/// The keys an import checks its items against: the table's and its global secondary indexes' key attributes, with
/// their types from `AttributeDefinitions`.
package struct DynamoDBStandInTableDefinition: Sendable {
    /// The table's own key attributes, partition key first.
    package var keyNames: [String]
    /// Every key attribute (the table's and its indexes') and its type: S, N or B.
    package var types: [String: String]
    /// The table's key attributes and its indexes' together.
    package var indexKeyNames: Set<String>

    package init(_ creation: DynamoDBStandInJSON) {
        keyNames = DynamoDBStandInTableSnapshot.keyNames(of: creation)
        var types: [String: String] = [:]
        for definition in creation["AttributeDefinitions"]?.array ?? [] {
            if let name = definition["AttributeName"]?.string, let type = definition["AttributeType"]?.string { types[name] = type }
        }
        self.types = types
        var names = Set(keyNames)
        for index in creation["GlobalSecondaryIndexes"]?.array ?? [] {
            names.formUnion(DynamoDBStandInTableSnapshot.keyNames(of: index))
        }
        indexKeyNames = names
    }

    /// An item's key as text, for keeping the last of several items with one key.
    package func keyText(of item: DynamoDBStandInJSON) -> String {
        DynamoDBStandInJSON.object(Dictionary(uniqueKeysWithValues: keyNames.compactMap { name in item[name].map { (name, $0) } })).text
    }

    /// Why DynamoDB would refuse `item` for this table, in DynamoDB's words; nil when it wouldn't.
    package func problem(with item: DynamoDBStandInJSON) -> String? {
        for name in keyNames {
            guard let value = item[name] else { return "One or more parameter values were invalid: Missing the key \(name) in the item" }
            if let type = types[name], value.object?.keys.first != type {
                return "One or more parameter values were invalid: Type mismatch for key \(name) expected: \(type) actual: "
                    + (value.object?.keys.first ?? "")
            }
        }
        for name in indexKeyNames.subtracting(keyNames) {
            if let value = item[name], let type = types[name], value.object?.keys.first != type {
                return "One or more parameter values were invalid: Type mismatch for Index Key \(name) Expected: \(type) Actual: "
                    + (value.object?.keys.first ?? "")
            }
        }
        return nil
    }

    /// A CSV row as an item: each column under its header, the key columns typed by their definitions and every other
    /// column a string, with empty columns left out.
    package func item(csv row: [String], headers: [String]) -> DynamoDBStandInJSON {
        var item: [String: DynamoDBStandInJSON] = [:]
        for (header, value) in zip(headers, row) where !value.isEmpty {
            let type = indexKeyNames.contains(header) ? types[header] ?? "S" : "S"
            item[header] = .object([type: .string(value)])
        }
        return .object(item)
    }
}

/// CSV as an import reads it: RFC 4180 fields split by one delimiter, a `"` inside a quoted field written `""`, and
/// rows ended by LF or CRLF (inside quotes, a line break is part of the field).
package enum DynamoDBStandInCSV {
    /// The rows of `text`, blank lines left out.
    package static func rows(_ text: String, delimiter: Unicode.Scalar = ",") -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var quoted = false
        var wasQuoted = false
        var scalars = text.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar?
        func endField() {
            row.append(String(field))
            field = String.UnicodeScalarView()
            wasQuoted = false
        }
        func endRow() {
            endField()
            if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
            row = []
        }
        while let scalar = pending ?? scalars.next() {
            pending = nil
            if quoted {
                if scalar == "\"" {
                    let next = scalars.next()
                    if next == "\"" {
                        field.append("\"")
                    } else {
                        quoted = false
                        pending = next
                    }
                } else {
                    field.append(scalar)
                }
                continue
            }
            switch scalar {
            case "\"" where field.isEmpty && !wasQuoted:
                quoted = true
                wasQuoted = true
            case delimiter:
                endField()
            case "\r":
                let next = scalars.next()
                if next != "\n" { pending = next }
                endRow()
            case "\n":
                endRow()
            default:
                field.append(scalar)
            }
        }
        if !field.isEmpty || !row.isEmpty || wasQuoted { endRow() }
        return rows
    }
}
